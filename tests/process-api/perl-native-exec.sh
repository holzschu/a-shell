#!/bin/dash
# Run in the directory containing the unpacked Perl and XS example packages.
set -eu
out=${1:?pass a fresh absolute output directory}
case "$out" in /*) ;; *) exit 64 ;; esac
mkdir "$out"

wasmkit perl-xs.wasm -Iaddons -Ilib fork.pl > "$out/fork"
printf 'PASS initial\nPASS child\nPASS parent\n' > "$out/fork.expected"
diff "$out/fork.expected" "$out/fork"

wasmkit perl-xs.wasm -Iaddons -Ilib exec.pl > "$out/child"
printf '%s\n' 'perl-child two words; $HOME' 'perl-parent' > "$out/child.expected"
diff "$out/child.expected" "$out/child"

perl_xs() {
    wasmkit perl-xs.wasm -Iaddons -Ilib -MText::CSV_XS -MCpanel::JSON::XS -e "$@"
}

perl_xs 'exec("echo", "direct", "two words;", q($HOME)); die "exec: $!"' > "$out/direct"
printf '%s\n' 'direct two words; $HOME' > "$out/direct.expected"
diff "$out/direct.expected" "$out/direct"

# Check waitpid with a match, no match and a missing input file.
test ! -e missing-grep-input
for expected in 0 1 2; do
    perl_xs '
        use strict;
        my $want = shift;
        my $pid = fork();
        die "fork: $!" unless defined $pid;
        if (!$pid) {
            my $csv = Text::CSV_XS->new();
            $csv->parse(q{grep,-q,"use Text::CSV_XS",fork.pl}) or exit 95;
            my $args = decode_json(encode_json([$csv->fields]));
            $args->[2] = "ASHELL_UNMATCHED_MARKER" if $want == 1;
            $args->[3] = "missing-grep-input" if $want == 2;
            exec(@$args) or exit 96;
        }
        waitpid($pid, 0) == $pid or die "wait: $!";
        die "unexpected status $?" unless $? == $want * 256;
        print "waited $want\n";
    ' "$expected" > "$out/status-$expected" 2> "$out/status-$expected.err"
    grep -qx "waited $expected" "$out/status-$expected"
done

# grep returns 1 for no match. A guest that returned from exec must fail instead.
status=0
perl_xs 'exec("grep", "-q", "ASHELL_UNMATCHED_MARKER", "fork.pl"); exit 99' || status=$?
test "$status" -eq 1
perl_xs 'exec("/tmp/echo", "unexpected"); exit($!{ENOENT} ? 0 : 99)' > "$out/denied"
test ! -s "$out/denied"
echo "Perl XS fork and native exec passed"

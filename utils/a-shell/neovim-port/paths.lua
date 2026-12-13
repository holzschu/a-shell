-- Copy beside a fresh sample.txt in a worker's writable directory. Run:
-- nvim --headless -u paths.lua sample.txt
vim.api.nvim_create_autocmd('VimEnter', {
  once = true,
  callback = function()
    local ok, err = pcall(function()
      local uv = vim.uv
      local state = vim.fn.stdpath('state')
      assert(vim.env.ASHELL_WORKER_PID, 'expected the a-Shell worker environment')
      assert(vim.startswith(state, vim.env.HOME .. '/Documents/'), 'state is outside Documents: ' .. state)

      vim.opt.undofile = true
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'edited by nvim' })
      vim.cmd('preserve')
      local swap = vim.fn.swapname(vim.api.nvim_get_current_buf())
      assert(vim.startswith(swap, state .. '/') and uv.fs_stat(swap), 'unexpected swap path: ' .. swap)
      vim.cmd('write')
      local undo = vim.fn.undofile(vim.fn.expand('%:p'))
      assert(vim.startswith(undo, state .. '/') and uv.fs_stat(undo), 'unexpected undo path: ' .. undo)
      vim.cmd('wshada')
      assert(uv.fs_stat(state .. '/shada/main.shada'), 'missing state ShaDa file')
      local log = vim.env.NVIM_LOG_FILE
      assert(log == state .. '/nvim.log' and uv.fs_stat(log), 'missing state log')
      for _, line in ipairs(vim.fn.readfile(log)) do
        assert(not line:find('Failed to start server', 1, true), line)
      end
      assert(not vim.api.nvim_exec2('messages', { output = true }).output:find('E303', 1, true))

      local address = vim.v.servername
      assert(address ~= '' and vim.fn.getftype(address) == 'socket', 'missing default RPC socket')
      -- sockconnect() can short-circuit a connection to this same Neovim instance.
      local pipe = uv.new_pipe(false)
      local reply, pipe_error
      local unpack = vim.mpack.Unpacker()
      pipe:connect(address, function(connect_error)
        pipe_error = connect_error
        if connect_error then return end
        pipe:read_start(function(read_error, bytes)
          pipe_error = read_error or (not bytes and 'RPC socket closed' or nil)
          if bytes then reply = unpack(bytes) end
        end)
        pipe:write(vim.mpack.encode({ 0, 1, 'nvim_eval', { '6 * 7' } }))
      end)
      vim.wait(2000, function() return reply or pipe_error end)
      pipe:close()
      assert(reply and vim.deep_equal(reply, { 1, 1, vim.NIL, 42 }), pipe_error or 'missing RPC reply')
    end)
    if not ok then
      io.stderr:write('NVIM_PATHS_FAIL: ' .. tostring(err) .. '\n')
      vim.cmd('cquit')
    else
      io.stdout:write('NVIM_PATHS_PASS\n')
      vim.cmd('quit')
    end
  end,
})

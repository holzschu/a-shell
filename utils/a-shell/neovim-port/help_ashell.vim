" The iOS worker has 35 MB. Keep help history without retaining hidden pages.
if &l:buftype ==# 'help' && !&l:modifiable && empty(&l:bufhidden)
  setlocal bufhidden=unload
  let b:undo_ftplugin = get(b:, 'undo_ftplugin', '') .. ' | setlocal bufhidden<'
endif

local M = {}

local mode_disabled = false
local relative_scrolloff = 0

-- Lookup tables built from the `disabled_*` option lists in `setup()`
local disabled = { filetypes = {}, buftypes = {}, modes = {} }

local function to_set(list)
  local set = {}
  for _, val in pairs(list) do
    set[val] = true
  end
  return set
end

-- Whether the plugin is off everywhere: through the `enabled` option or the current mode
local function is_globally_disabled()
  if M.opts.enabled ~= nil then
    local enabled = M.opts.enabled
    if type(enabled) == 'function' then
      enabled = enabled()
    end

    if not enabled then
      return true
    end
  end

  return mode_disabled
end

-- Whether the buffer of a window (default: the current one) has a disabled filetype or buftype
local function is_buf_disabled(win)
  local buf = vim.api.nvim_win_get_buf(win or 0)
  return disabled.filetypes[vim.bo[buf].filetype] == true or disabled.buftypes[vim.bo[buf].buftype] == true
end

local function is_disabled()
  return is_globally_disabled() or is_buf_disabled()
end

local function check_eof_scrolloff(ev)
  if ev ~= nil and ev.event == 'WinNew' then
    -- During `WinNew` the new window still shows its parent's buffer and window options ('filetype',
    -- 'diff', 'cursorbind', ...). Scrolling it then acts on the parent's buffer: in diff mode a completion
    -- menu float drags the parent's cursor along through 'cursorbind', and `disabled_filetypes` sees the
    -- parent's filetype. Check the window once it is set up, and only if it took the focus.
    local new_win = vim.api.nvim_get_current_win()
    vim.schedule(function()
      if vim.api.nvim_win_is_valid(new_win) and vim.api.nvim_get_current_win() == new_win then
        check_eof_scrolloff()
      end
    end)
    return
  end

  if is_disabled() then
    return
  end

  if M.opts.floating == false then
    local curr_win = vim.api.nvim_win_get_config(0)
    if curr_win.relative ~= '' then
      return
    end
  end

  local win_id = vim.api.nvim_get_current_win()
  if ev ~= nil and ev.event == 'WinScrolled' then
    local win_event = vim.v.event[tostring(win_id)]
    if win_event ~= nil and win_event.topline <= 0 then
      return
    end
  end

  local win_height = vim.fn.winheight(0)
  local win_cur_line = vim.fn.winline()
  local visual_distance_to_eof = win_height - win_cur_line
  -- Nvim never keeps more than half the window above and below the cursor: with a larger value (e.g. the
  -- global 'scrolloff' in a small float, which the plugin doesn't manage) the check would fire on every move
  local scrolloff = math.min(vim.wo[win_id].scrolloff, math.floor((win_height - 1) / 2))

  if visual_distance_to_eof < scrolloff then
    -- Move `topline` down until enough screen rows are scrolled: a wrapped line counts as all of its rows
    -- and a closed fold as one. Never move it past the cursor line, as that would move the cursor.
    local topline = vim.fn.winsaveview().topline
    local cursor_line = vim.api.nvim_win_get_cursor(win_id)[1]
    local rows_left = scrolloff - visual_distance_to_eof
    while rows_left > 0 and topline < cursor_line do
      local fold_end = vim.fn.foldclosedend(topline)
      local line_end = fold_end ~= -1 and fold_end or topline
      rows_left = rows_left - vim.api.nvim_win_text_height(win_id, { start_row = topline - 1, end_row = line_end - 1 }).all
      topline = line_end + 1
    end
    vim.fn.winrestview({
      skipcol = 0, -- Without this, `gg` `G` can cause the cursor position to be shown incorrectly
      topline = topline,
    })
  end
end

local default_opts = {
  pattern = '*',
  insert_mode = false,
  floating = true,
  disabled_filetypes = { 'terminal' },
  disabled_buftypes = { 'prompt' },
  disabled_modes = { 't', 'nt' },
  relative_scrolloff = 0,
  enabled = true,
}

-- Window variable holding the window-local 'scrolloff' value set by the plugin. A window whose local value
-- differs from it (e.g. set by a terminal autocmd or a completion menu) is left alone.
local owned_var = 'scrollEOF_scrolloff'

local function get_local_scrolloff(win)
  return vim.api.nvim_get_option_value('scrolloff', { win = win, scope = 'local' })
end

-- A new window copies the local 'scrolloff' of the window it was split from, but not its variables
local function inherit_owned_scrolloff()
  local win = vim.api.nvim_get_current_win()
  local prev = vim.fn.winnr('#')
  local source
  if prev ~= 0 then
    source = vim.fn.win_getid(prev)
  elseif vim.fn.tabpagenr('#') ~= 0 then
    -- First window of a new tab page: it comes from the current window of the previous one
    source = vim.api.nvim_tabpage_get_win(vim.api.nvim_list_tabpages()[vim.fn.tabpagenr('#')])
  else
    return
  end
  local value = vim.w[source][owned_var]
  if value ~= nil and value == get_local_scrolloff(win) then
    vim.w[win][owned_var] = value
  end
end

local function vim_resized_cb(ev)
  if is_globally_disabled() then
    return
  end

  ---@type integer[]
  local win_ids = {}
  if ev ~= nil and ev.event == "WinResized" then
    win_ids = vim.v.event.windows or {}
  else
    table.insert(win_ids, vim.api.nvim_get_current_win())
  end

  for _, id in ipairs(win_ids) do
    if not vim.api.nvim_win_is_valid(id) or vim.api.nvim_win_get_config(id).relative ~= '' or is_buf_disabled(id) then
      goto continue
    end

    -- Only change a local value that is unset (-1) or that the plugin set itself
    local local_scrolloff = get_local_scrolloff(id)
    if local_scrolloff ~= -1 and local_scrolloff ~= vim.w[id][owned_var] then
      goto continue
    end

    local win_height = vim.fn.winheight(id)
    local scrolloff
    if relative_scrolloff > 1 then
      scrolloff = math.floor(win_height / relative_scrolloff)
    else
      local half_win_height = math.floor(win_height / 2)
      -- The global value: `vim.o` gives the current window's local value, which the plugin may have lowered
      if vim.go.scrolloff < half_win_height then
        scrolloff = vim.go.scrolloff
      else
        scrolloff = (win_height % 2 == 0 and half_win_height > 0) and half_win_height - 1 or half_win_height
      end
    end

    vim.wo[id].scrolloff = scrolloff
    vim.w[id][owned_var] = scrolloff
    ::continue::
  end
end

function M.setup(opts)
  -- Build a new table instead of modifying `opts` or `default_opts`, so that
  -- calling `setup()` again (e.g. when reloading the config) works.
  M.opts = vim.tbl_extend('force', {}, default_opts, opts or {})

  disabled.filetypes = to_set(M.opts.disabled_filetypes)
  disabled.buftypes = to_set(M.opts.disabled_buftypes)
  disabled.modes = to_set(M.opts.disabled_modes)

  local autocmds = { 'CursorMoved', 'WinScrolled', "WinNew", }
  if M.opts.insert_mode then
    table.insert(autocmds, 'CursorMovedI')
  end

  relative_scrolloff = M.opts.relative_scrolloff

  local scrollEOF_group = vim.api.nvim_create_augroup('ScrollEOF', { clear = true })

  vim.api.nvim_create_autocmd('ModeChanged', {
    group = scrollEOF_group,
    pattern = M.opts.pattern,
    callback = function()
      mode_disabled = disabled.modes[vim.api.nvim_get_mode().mode] == true
    end,
  })

  vim.api.nvim_create_autocmd('WinNew', {
    group = scrollEOF_group,
    pattern = M.opts.pattern,
    callback = inherit_owned_scrolloff,
  })

  vim.api.nvim_create_autocmd({ 'WinResized', 'WinEnter' }, {
    group = scrollEOF_group,
    pattern = M.opts.pattern,
    callback = vim_resized_cb,
  })

  vim.api.nvim_create_autocmd(autocmds, {
    group = scrollEOF_group,
    pattern = M.opts.pattern,
    callback = check_eof_scrolloff,
  })

  vim_resized_cb()
  check_eof_scrolloff(nil)
  vim.schedule(function()
    vim_resized_cb()
    check_eof_scrolloff()
  end)
end

return M

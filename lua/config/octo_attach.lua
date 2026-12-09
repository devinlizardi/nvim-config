local M = {}

M.media_exts = { png = true, jpg = true, jpeg = true, gif = true, svg = true, mp4 = true, mov = true, webm = true }
M.save_timeout_ms = 20000
M.picker_dir = vim.env.HOME .. "/Desktop"

local busy = {}
local pending_put
local stream
local paste_wrapped = false

local function notify(msg, level, id)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "Octo attach", id = id })
end

local function is_media_file(path)
  local ext = path:match("%.([^./]+)$")
  if not ext or not M.media_exts[ext:lower()] then
    return false
  end
  local stat = vim.uv.fs_stat(path)
  return stat ~= nil and stat.type == "file"
end

function M.resolve_path(line)
  local path = vim.trim(line)
  if path:sub(1, 2) == "~/" then
    path = vim.env.HOME .. path:sub(2)
  end
  if path:sub(1, 1) ~= "/" or path:find("[<>]") then
    return nil
  end
  if is_media_file(path) then
    return path
  end
  local unescaped = path:gsub("\\(.)", "%1")
  if unescaped ~= path and is_media_file(unescaped) then
    return unescaped
  end
  return nil
end

function M.media_paths(lines)
  local paths = {}
  for _, line in ipairs(lines) do
    if vim.trim(line) ~= "" then
      local path = M.resolve_path(line)
      if not path then
        return nil
      end
      table.insert(paths, path)
    end
  end
  return #paths > 0 and paths or nil
end

function M.reference(path)
  local name = vim.fs.basename(path):gsub("%.[^.]+$", "")
  local alt = name:gsub("[%[%]\\]", "\\%0")
  return ("![%s](<%s>)"):format(alt, path)
end

function M.references(paths)
  return vim.tbl_map(M.reference, paths)
end

function M.local_references(body)
  local paths, seen = {}, {}
  for path in body:gmatch("!%[.-%]%(<([^<>\n]+)>%)") do
    if path:sub(1, 1) == "/" and not seen[path] then
      seen[path] = true
      table.insert(paths, path)
    end
  end
  return paths
end

function M.partition(paths)
  local attach, skipped = {}, {}
  for _, path in ipairs(paths) do
    table.insert(is_media_file(path) and attach or skipped, path)
  end
  return attach, skipped
end

function M.clean_stderr(text)
  local out, in_hint = {}, false
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    if line:match("^hint:") then
      in_hint = true
    elseif not (in_hint and line:match("^%s")) then
      in_hint = false
      if vim.trim(line) ~= "" then
        table.insert(out, line)
      end
    end
  end
  return table.concat(out, "\n")
end

function M.target_from_name(name)
  local repo, number = name:match("^octo://(.+)/pull/(%d+)$")
  if repo then
    return { repo = repo, number = tonumber(number) }
  end
  return nil
end

function M.busy(buf)
  return busy[buf] == true
end

local function convert(lines)
  local paths = M.media_paths(lines)
  return paths and M.references(paths) or lines
end

local function complete_lines_ok(lines)
  for i = 1, #lines - 1 do
    if vim.trim(lines[i]) ~= "" and not M.resolve_path(lines[i]) then
      return false
    end
  end
  return true
end

function M.paste(orig, lines, phase)
  if phase == -1 or phase == 1 then
    stream = nil
    if not vim.b.octo_attach or vim.api.nvim_get_mode().mode:find("^[ct]") then
      return orig(lines, phase)
    end
    if phase == -1 then
      return orig(convert(lines), -1)
    end
    stream = { lines = vim.list_extend({}, lines) }
  elseif not stream then
    return orig(lines, phase)
  elseif stream.passthrough then
    if phase == 3 then
      stream = nil
    end
    return orig(lines, phase)
  else
    local acc = stream.lines
    acc[#acc] = acc[#acc] .. lines[1]
    vim.list_extend(acc, lines, 2)
  end
  if phase == 3 then
    local acc = stream.lines
    stream = nil
    return orig(convert(acc), -1)
  end
  if not complete_lines_ok(stream.lines) then
    stream.passthrough = true
    return orig(stream.lines, 1)
  end
  return true
end

function M._put_pending()
  local put = pending_put
  pending_put = nil
  if put then
    vim.api.nvim_put(put.lines, put.type, put.after, true)
  end
end

local function put_expr(key)
  return function()
    local reg = vim.v.register
    local paths = M.media_paths(vim.fn.getreg(reg, 1, true))
    if paths then
      pending_put = {
        lines = M.references(paths),
        type = vim.fn.getregtype(reg) == "V" and "l" or "c",
        after = key == "p",
      }
      return "<Cmd>lua require('config.octo_attach')._put_pending()<CR>"
    end
    local plug = key == "p" and "<Plug>(YankyPutAfter)" or "<Plug>(YankyPutBefore)"
    return vim.fn.maparg(plug, "n") ~= "" and plug or key
  end
end

function M.upload(target, paths, on_done)
  local cmd = { "gh", "pr", "edit", tostring(target.number), "--repo", target.repo }
  for _, path in ipairs(paths) do
    vim.list_extend(cmd, { "--attach", path })
  end
  vim.system(
    cmd,
    { text = true },
    vim.schedule_wrap(function(res)
      on_done(res.code == 0, M.clean_stderr(res.stderr or ""))
    end)
  )
end

function M.remote_has(target, paths, on_done)
  vim.system(
    { "gh", "pr", "view", tostring(target.number), "--repo", target.repo, "--json", "body", "--jq", ".body" },
    { text = true },
    vim.schedule_wrap(function(res)
      local body = res.code == 0 and res.stdout or ""
      for _, path in ipairs(paths) do
        if not body:find("<" .. path .. ">", 1, true) then
          return on_done(false)
        end
      end
      on_done(true)
    end)
  )
end

local function octo_saving(octo_buf)
  return octo_buf.bodyMetadata.dirty or (octo_buf.titleMetadata or {}).dirty
end

local function wait_for_body_save(octo_buf, on_done)
  local deadline = vim.uv.now() + M.save_timeout_ms
  local function poll()
    if not octo_saving(octo_buf) then
      return on_done(true)
    end
    if vim.uv.now() >= deadline then
      return on_done(false)
    end
    vim.defer_fn(poll, 200)
  end
  poll()
end

-- load_buffer would re-render after its async fetch and drop edits made meanwhile
local function refresh(buf, tick, on_done)
  local octo = require("octo")
  local info = require("octo.uri").parse(vim.api.nvim_buf_get_name(buf))
  octo.load(info.repo, info.kind, info.id, info.hostname, function(obj)
    if not vim.api.nvim_buf_is_loaded(buf) then
      return
    end
    if vim.api.nvim_buf_get_changedtick(buf) ~= tick then
      return on_done(false)
    end
    local cursors = {}
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
      cursors[win] = vim.api.nvim_win_get_cursor(win)
    end
    vim.api.nvim_buf_call(buf, function()
      octo.create_buffer(info.kind, obj, info.repo, false, info.hostname)
    end)
    local last = vim.api.nvim_buf_line_count(buf)
    for win, pos in pairs(cursors) do
      pcall(vim.api.nvim_win_set_cursor, win, { math.min(pos[1], last), pos[2] })
    end
    on_done(true)
  end)
end

local function after_write(buf)
  local octo_buf = (_G.octo_buffers or {})[buf]
  local target = M.target_from_name(vim.api.nvim_buf_get_name(buf))
  if not target or not octo_buf or octo_buf.kind ~= "pull" or not octo_buf.bodyMetadata then
    return
  end
  for _, comment in ipairs(octo_buf.commentsMetadata or {}) do
    if #M.local_references(comment.body or "") > 0 then
      notify("Local media in comments isn't uploaded; only the PR description is.", vim.log.levels.WARN)
      break
    end
  end
  local attach, skipped = M.partition(M.local_references(octo_buf.bodyMetadata.body or ""))
  if #skipped > 0 then
    notify("Not uploaded (missing or not media):\n" .. table.concat(skipped, "\n"), vim.log.levels.WARN)
  end
  if #attach == 0 then
    return
  end
  if busy[buf] then
    notify(("An upload to #%d is already running."):format(target.number), vim.log.levels.WARN)
    return
  end
  busy[buf] = true
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local id = "octo_attach_" .. buf
  notify(("Uploading %d file(s) to #%d…"):format(#attach, target.number), nil, id)

  local function finish(ok, err)
    busy[buf] = nil
    if not ok then
      notify("Upload failed; the buffer is unchanged.\n" .. err, vim.log.levels.ERROR, id)
      return
    end
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local attached = ("Attached %d file(s) to #%d"):format(#attach, target.number)
    notify(("Uploaded %d file(s) to #%d; refreshing the buffer…"):format(#attach, target.number), nil, id)
    refresh(buf, tick, function(refreshed)
      if refreshed then
        return notify(attached .. ".", nil, id)
      end
      notify(
        attached
          .. ", but the buffer was edited meanwhile, so it wasn't refreshed. The description on GitHub has the asset URLs:"
          .. " :Octo reload shows them and drops your edits; :w saves your edits and uploads the files again.",
        vim.log.levels.WARN,
        id
      )
    end)
  end

  -- When octo isn't sending the body, GitHub's copy may lack the <path> refs, and gh would append the files
  local saving = octo_saving(octo_buf)
  wait_for_body_save(octo_buf, function(saved)
    if saving and saved then
      return M.upload(target, attach, finish)
    end
    M.remote_has(target, attach, function(present)
      if present then
        return M.upload(target, attach, finish)
      end
      finish(
        false,
        saving and "octo did not save the description, so nothing was attached. Fix the error and :w again."
          or "The description on GitHub doesn't have these local references, so nothing was attached. :Octo reload shows it."
      )
    end)
  end)
end

function M.on_write(buf)
  vim.schedule(function()
    after_write(buf)
  end)
end

function M.insert_chosen(buf, win, file)
  local ok, lines = pcall(vim.fn.readfile, file)
  os.remove(file)
  if not ok then
    return
  end
  local paths, skipped = {}, {}
  for _, line in ipairs(lines) do
    if vim.trim(line) ~= "" then
      local path = M.resolve_path(line)
      table.insert(path and paths or skipped, path or line)
    end
  end
  if #skipped > 0 then
    notify("Skipped (not a media file):\n" .. table.concat(skipped, "\n"), vim.log.levels.WARN)
  end
  if #paths == 0 then
    return
  end
  if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
    notify("The PR buffer left its window; nothing was inserted.", vim.log.levels.WARN)
    return
  end
  vim.api.nvim_win_call(win, function()
    vim.api.nvim_put(M.references(paths), "l", true, true)
  end)
end

function M.pick(buf)
  local win = vim.api.nvim_get_current_win()
  local file = vim.fn.tempname()
  local term = Snacks.terminal.open(
    { "spf", "--chooser-file", file, M.picker_dir },
    -- snacks' auto_close wipes the buffer and its augroup before later TermClose handlers run
    { auto_close = false, win = { position = "float", width = 0.9, height = 0.9 } }
  )
  term:on("TermClose", function()
    if vim.v.event.status == 0 then
      term:close()
    end
    vim.schedule(function()
      M.insert_chosen(buf, win, file)
    end)
  end, { buf = true })
end

local function attach(buf)
  if vim.b[buf].octo_attach or not M.target_from_name(vim.api.nvim_buf_get_name(buf)) then
    return
  end
  vim.b[buf].octo_attach = true
  local opts = { buffer = buf, expr = true, remap = true }
  vim.keymap.set("n", "p", put_expr("p"), vim.tbl_extend("force", opts, { desc = "Put (media paths as references)" }))
  vim.keymap.set(
    "n",
    "P",
    put_expr("P"),
    vim.tbl_extend("force", opts, { desc = "Put before (media paths as references)" })
  )
  vim.keymap.set("n", "<leader>ga", function()
    M.pick(buf)
  end, { buffer = buf, desc = "Attach media with spf (Octo)" })
end

function M.setup()
  local group = vim.api.nvim_create_augroup("octo_attach", { clear = true })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "octo",
    callback = function(ev)
      attach(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = group,
    pattern = "octo://*",
    callback = function(ev)
      M.on_write(ev.buf)
    end,
  })
  if not paste_wrapped then
    paste_wrapped = true
    local orig = vim.paste
    vim.paste = function(lines, phase)
      return M.paste(orig, lines, phase)
    end
  end
end

return M

local api = vim.api

-- auto-reload files changed on disk (agents, git, etc.)
-- ponytail: 1s poll, swap to vim.uv.new_fs_event per buffer if lag bothers you
vim.o.autoread = true
vim.uv.new_timer():start(1000, 1000, vim.schedule_wrap(function()
    if vim.fn.mode() ~= "c" and vim.fn.getcmdwintype() == "" then
        vim.cmd("silent! checktime")
    end
end))

local function tty(seq)
    if vim.env.TMUX then seq = "\027Ptmux;" .. seq:gsub("\027", "\027\027") .. "\027\\" end
    api.nvim_ui_send(seq)
end

-- big markdown headings: a terminal has one font size, so h1-h3 are drawn as images
-- (svg -> png -> kitty graphics) and anchored to the text with unicode placeholder cells.
-- Other terminals, h4-h6 and headings too long to enlarge keep render-markdown's plain style.
local HEAD_SCALE = { 2.6, 1.9, 1.5 } -- font size per level, relative to normal text
local HEAD_FONT = "JetBrainsMono Nerd Font"
local ROW_MARK = { "\u{0305}", "\u{030D}", "\u{030E}", "\u{0310}" } -- kitty's row/column diacritics
local head_ns = api.nvim_create_namespace("MdHeadings")
local next_img = (vim.uv.os_getpid() % 0xFFFF) * 256 + 1 -- 24 bit: the id travels as the fg color

local function big_headings(buf, win)
    local term, cw, ch = vim.env.TERM or "", 17, 37
    if vim.env.TMUX then
        local out = vim.fn.system({ "tmux", "display", "-p", "-t", vim.env.TMUX_PANE or "",
            "#{client_termname} #{client_cell_width} #{client_cell_height}" })
        local t, w, h = out:match("(%S+) (%d+) (%d+)")
        term, w, h = t or "", tonumber(w) or 0, tonumber(h) or 0
        if w > 0 and h > 0 then cw, ch = w, h end
    end
    if not (term:find("ghostty") or term:find("kitty")) or vim.fn.executable("magick") == 0 then return end
    if vim.env.TMUX then vim.fn.system({ "tmux", "set", "-p", "-t", vim.env.TMUX_PANE or "", "allow-passthrough", "on" }) end

    local images, render = {}, nil -- images[key] = { id, ready }

    local function make(key, text, color, scale, cols, rows)
        local img = { id = next_img }
        next_img = next_img + 1
        images[key] = img
        api.nvim_set_hl(0, "MdHead" .. img.id, { fg = img.id })
        local w, h, size = cols * cw, rows * ch, cw / 0.6 * scale -- monospace advance = 0.6em
        local svg = ('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d"><text x="0" y="%.1f" '
            .. 'font-family="%s, monospace" font-weight="bold" font-size="%.1f" fill="%s" xml:space="preserve">%s</text></svg>')
            :format(w, h, h / 2 + size * 0.36, HEAD_FONT, size, color,
                (text:gsub("[&<>]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;" })))
        vim.system({ "magick", "-background", "none", "svg:-", "png:-" }, { stdin = svg, text = false }, vim.schedule_wrap(function(res)
            if images[key] ~= img or res.code ~= 0 or #res.stdout == 0 then return end
            local data = vim.base64.encode(res.stdout)
            for i = 1, #data, 4096 do
                local more = i + 4096 <= #data and 1 or 0
                local head = i == 1 and ("a=T,U=1,f=100,q=2,i=%d,c=%d,r=%d,m=%d"):format(img.id, cols, rows, more)
                    or ("q=2,m=%d"):format(more)
                tty("\027_G" .. head .. ";" .. data:sub(i, i + 4095) .. "\027\\")
            end
            img.ready = true
            render()
        end))
        return img
    end

    function render()
        if not (api.nvim_buf_is_valid(buf) and api.nvim_win_is_valid(win)) then return end
        api.nvim_buf_clear_namespace(buf, head_ns, 0, -1)
        if not vim.fn.mode():find("^[nct]") then return end -- raw text while editing, like render-markdown
        local parser = vim.treesitter.get_parser(buf, "markdown")
        local query = vim.treesitter.query.parse("markdown", "(atx_heading) @h")
        for _, node in query:iter_captures(parser:parse()[1]:root(), buf) do
            local row = node:start()
            local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
            local marks, text = line:match("^%s*(#+)%s+(.-)%s*$")
            local scale = marks and HEAD_SCALE[#marks]
            if scale then
                text = text:gsub("%s+#+$", ""):gsub("!?%[(.-)%]%(.-%)", "%1"):gsub("%*%*", ""):gsub("`", "")
                local cells = vim.fn.strdisplaywidth(text)
                scale = math.min(scale, api.nvim_win_get_width(win) / math.max(cells, 1))
                if cells > 0 and scale >= 1.2 then
                    local cols, rows = math.floor(cells * scale + 0.999), math.ceil(scale)
                    local fg = api.nvim_get_hl(0, { name = "RenderMarkdownH" .. #marks, link = false }).fg
                    local color = ("#%06x"):format(fg or 0x7aa2f7)
                    local key = table.concat({ text, color, cols, rows }, "\0")
                    local img = images[key] or make(key, text, color, scale, cols, rows)
                    if img.ready then
                        local rows_vt = {}
                        for r = 1, rows do
                            local cell = "\u{10EEEE}" .. ROW_MARK[r]
                            rows_vt[r] = { { cell .. ROW_MARK[1] .. cell:rep(cols - 1), "MdHead" .. img.id } }
                        end
                        api.nvim_buf_set_extmark(buf, head_ns, row, 0, {
                            end_col = #line, conceal = "", priority = 5000,
                            virt_text = table.remove(rows_vt, 1), virt_text_win_col = 0, virt_lines = rows_vt,
                        })
                    end
                end
            end
        end
    end

    local aus = {
        api.nvim_create_autocmd({ "TextChanged", "ModeChanged" }, { buffer = buf, callback = render }),
        api.nvim_create_autocmd({ "VimResized", "ColorScheme" }, { callback = vim.schedule_wrap(render) }),
    }
    api.nvim_create_autocmd("BufWipeout", {
        buffer = buf,
        callback = function()
            pcall(api.nvim_del_autocmd, aus[2])
            for _, img in pairs(images) do tty("\027_Ga=d,d=I,q=2,i=" .. img.id .. "\027\\") end
            images = {}
        end,
    })
    render()
end

-- fullscreen markdown preview: separate buffer mirrored both ways with the real file,
-- only this buffer gets rendered (see render-markdown `ignore` in lazy/gui.lua)
-- <leader>mf toggles; :w saves the real file
local MD_PAD_X, MD_PAD_Y = 6, 2 -- preview padding, in cells
local md = {}
local applying = false
local function mirror(from, to)
    api.nvim_buf_attach(from, false, {
        on_lines = function(_, _, _, first, last, new_last)
            if not api.nvim_buf_is_valid(to) then return true end
            if applying then return end
            local lines = api.nvim_buf_get_lines(from, first, new_last, false)
            vim.schedule(function()
                if not api.nvim_buf_is_valid(to) then return end
                applying = true
                pcall(api.nvim_buf_set_lines, to, first, last, false, lines)
                applying = false
            end)
        end,
    })
end
-- checkboxes: "[ ]" / "[]" <-> "[x]", by click on the box or <CR> anywhere on the line
local function checkbox_at(lnum)
    local line = api.nvim_buf_get_lines(0, lnum - 1, lnum, false)[1] or ""
    local pre, state = line:match("^(%s*[-*+] )%[([ xX]?)%]")
    if not pre then pre, state = line:match("^(%s*%d+[.)] )%[([ xX]?)%]") end
    return pre, state
end
local function toggle_checkbox(buf, lnum, pre, state)
    api.nvim_buf_set_text(buf, lnum - 1, #pre, lnum - 1, #pre + #state + 2, { state:lower() == "x" and "[ ]" or "[x]" })
end
local function click_checkbox()
    local m = vim.fn.getmousepos()
    if m.winid ~= api.nvim_get_current_win() or m.line == 0 then return end
    local pre, state = checkbox_at(m.line)
    if not pre or m.screenrow ~= vim.fn.screenpos(m.winid, m.line, 1).row then return end
    local col, indent = m.wincol - 1, #pre:match("^%s*")
    if col < indent or col > #pre + 2 then return end -- outside the box
    local buf = api.nvim_get_current_buf()
    vim.schedule(function() toggle_checkbox(buf, m.line, pre, state) end) -- expr mappings can't edit text
    return true
end
local function enter_checkbox()
    local lnum = api.nvim_win_get_cursor(0)[1]
    local pre, state = checkbox_at(lnum)
    if pre then toggle_checkbox(0, lnum, pre, state) else vim.cmd("normal! \r") end
end
local function md_float(path)
    if md.win and api.nvim_win_is_valid(md.win) then
        if api.nvim_get_current_win() == md.win then
            api.nvim_win_close(md.win, true) -- edits are already mirrored to the real buffer
        else
            api.nvim_set_current_win(md.win)
        end
        return
    end
    if not path or path == "" then
        path = vim.bo.filetype == "markdown" and api.nvim_buf_get_name(0) or "README.md"
    end
    md.prev = api.nvim_get_current_win()
    local src = vim.fn.bufadd(path)
    vim.fn.bufload(src)
    vim.bo[src].buflisted = true

    local buf = api.nvim_create_buf(false, true)
    vim.b[buf].md_preview = true
    api.nvim_buf_set_lines(buf, 0, -1, false, api.nvim_buf_get_lines(src, 0, -1, false))
    api.nvim_buf_set_name(buf, "mdpreview://" .. path)
    vim.bo[buf].buftype = "acwrite"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].modified = false
    vim.bo[buf].filetype = "markdown"
    pcall(vim.treesitter.start, buf, "markdown") -- your FileType autocmd stops it; hiding links/backticks needs it
    api.nvim_create_autocmd("BufWriteCmd", {
        buffer = buf,
        callback = function()
            api.nvim_buf_call(src, function() vim.cmd("write") end)
            vim.bo[buf].modified = false
        end,
    })
    mirror(src, buf)
    mirror(buf, src)

    local line = api.nvim_win_get_buf(md.prev) == src and api.nvim_win_get_cursor(md.prev)[1] or 1
    -- empty fullscreen backdrop, text window inset on top of it = padding
    local bg_buf = api.nvim_create_buf(false, true)
    vim.bo[bg_buf].bufhidden = "wipe"
    local bg = api.nvim_open_win(bg_buf, false, {
        relative = "editor", row = 0, col = 0, border = "none", style = "minimal",
        focusable = false, zindex = 49,
        width = 9999, height = 9999, -- nvim clamps to the screen, also on resize
    })
    local function inset()
        return {
            relative = "editor", row = MD_PAD_Y, col = MD_PAD_X, border = "none",
            width = math.max(1, vim.o.columns - 2 * MD_PAD_X),
            height = math.max(1, vim.o.lines - vim.o.cmdheight - 2 * MD_PAD_Y),
        }
    end
    md.win = api.nvim_open_win(buf, true, inset())
    local win = md.win
    local resize = api.nvim_create_autocmd("VimResized", {
        callback = function()
            if api.nvim_win_is_valid(win) then api.nvim_win_set_config(win, inset()) end
        end,
    })
    api.nvim_create_autocmd("BufWipeout", {
        buffer = buf,
        callback = vim.schedule_wrap(function()
            pcall(api.nvim_del_autocmd, resize)
            pcall(api.nvim_win_close, bg, true)
        end),
    })
    vim.wo[md.win].wrap = true
    vim.wo[md.win].linebreak = true
    vim.wo[md.win].number = false
    vim.wo[md.win].relativenumber = false
    vim.wo[md.win].signcolumn = "no"
    vim.wo[md.win].fillchars = "eob: "
    vim.wo[md.win].colorcolumn = ""
    api.nvim_win_set_cursor(md.win, { line, 0 })
    big_headings(buf, md.win)
    vim.keymap.set("n", "<CR>", enter_checkbox, { buffer = buf, desc = "Toggle checkbox on this line" })
    -- multi-clicks too, so fast clicking a box toggles instead of selecting
    for _, key in ipairs({ "<LeftMouse>", "<2-LeftMouse>", "<3-LeftMouse>", "<4-LeftMouse>" }) do
        vim.keymap.set("n", key, function() return click_checkbox() and "" or key end,
            { buffer = buf, expr = true, desc = "Toggle clicked checkbox" })
    end
end
api.nvim_create_user_command("MdFloat", function(o) md_float(o.args) end, { nargs = "?", complete = "file" })
vim.keymap.set("n", "<leader>mf", md_float, { desc = "Markdown preview (toggle)" })

-- reference arrows: real curved lines drawn OVER the code from the symbol under the cursor
-- to every visible reference. svg -> png (magick) -> kitty graphics protocol (ghostty/kitty).
-- inside tmux the escapes go through passthrough, enabled for this pane only at runtime.
-- ponytail: cleared on any cursor move/scroll; assumes tmux status bar at the bottom.
local IMG_ID, CW, CH = 4242, 10, 22 -- fake cell px size; terminal scales image to the grid
local gen = 0

local function clear_arrows()
    gen = gen + 1
    tty("\027_Ga=d,d=i,i=" .. IMG_ID .. ",q=2\027\\")
end

local function show_png(png)
    local top, left = 0, 0
    if vim.env.TMUX then
        local out = vim.fn.system({ "tmux", "display", "-p", "-t", vim.env.TMUX_PANE or "", "#{pane_top} #{pane_left}" })
        top, left = out:match("(%d+) (%d+)")
        top, left = tonumber(top) or 0, tonumber(left) or 0
    end
    local data = vim.base64.encode(png)
    local seq = { ("\0277\027[%d;%dH"):format(top + 1, left + 1) }
    for i = 1, #data, 4096 do
        local chunk, more = data:sub(i, i + 4095), (i + 4096 <= #data) and 1 or 0
        local head = i == 1
            and ("a=T,f=100,q=2,C=1,i=%d,c=%d,r=%d,m=%d"):format(IMG_ID, vim.o.columns, vim.o.lines, more)
            or ("m=%d"):format(more)
        seq[#seq + 1] = "\027_G" .. head .. ";" .. chunk .. "\027\\"
    end
    seq[#seq + 1] = "\0278"
    tty(table.concat(seq))
end

local function draw_arrows()
    clear_arrows()
    local my_gen, buf, win = gen, api.nvim_get_current_buf(), api.nvim_get_current_win()
    local client = vim.lsp.get_clients({ bufnr = buf, method = "textDocument/references" })[1]
    if not client then return end
    local params = vim.lsp.util.make_position_params(0, client.offset_encoding)
    params.context = { includeDeclaration = true }
    local r0, c0 = unpack(api.nvim_win_get_cursor(0))
    client:request("textDocument/references", params, function(err, result)
        if my_gen ~= gen or err or not result or not api.nvim_win_is_valid(win) then return end
        local uri, anchor, targets = vim.uri_from_bufnr(buf), nil, {}
        for _, loc in ipairs(result) do
            if loc.uri == uri then
                local s, e = loc.range.start, loc.range["end"]
                local l = api.nvim_buf_get_lines(buf, s.line, s.line + 1, false)[1] or ""
                local sb = vim.str_byteindex(l, client.offset_encoding, s.character, false)
                local eb = vim.str_byteindex(l, client.offset_encoding, e.character, false)
                local p = vim.fn.screenpos(win, s.line + 1, sb + 1)
                local width = vim.fn.strdisplaywidth(l:sub(sb + 1, eb))
                if s.line + 1 == r0 and sb <= c0 and c0 < eb then
                    anchor = p.row > 0 and { x = (p.col - 1 + width / 2) * CW, y = p.row * CH - 2 } or nil
                elseif p.row > 0 then
                    targets[#targets + 1] = { x = (p.col - 1 + width / 2) * CW, y = (p.row - 1) * CH + 2 }
                end
            end
        end
        if not anchor or #targets == 0 then return end

        local hl = api.nvim_get_hl(0, { name = "DiagnosticInfo", link = false })
        local color = hl.fg and ("#%06x"):format(hl.fg) or "#7fb4ca"
        local paths = {}
        for _, t in ipairs(targets) do
            local dx, dy = t.x - anchor.x, t.y - anchor.y
            local cx, cy = (anchor.x + t.x) / 2 - dy * 0.3, (anchor.y + t.y) / 2 + dx * 0.3
            paths[#paths + 1] = ('<path d="M%.1f %.1f Q%.1f %.1f %.1f %.1f" marker-end="url(#a)"/>')
                :format(anchor.x, anchor.y, cx, cy, t.x, t.y)
        end
        local svg = table.concat({
            ('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d">'):format(vim.o.columns * CW, vim.o.lines * CH),
            ('<defs><marker id="a" markerWidth="8" markerHeight="8" refX="7" refY="4" orient="auto">'
                .. '<path d="M0 0 L8 4 L0 8 z" fill="%s"/></marker></defs>'):format(color),
            ('<g fill="none" stroke="%s" stroke-width="1.6" stroke-linecap="round" opacity="0.9">'):format(color),
            table.concat(paths), "</g></svg>",
        })
        vim.system({ "magick", "-background", "none", "svg:-", "png:-" }, { stdin = svg, text = false }, function(res)
            vim.schedule(function()
                if my_gen == gen and res.code == 0 and #res.stdout > 0 then show_png(res.stdout) end
            end)
        end)
    end, buf)
end
local arrows_group = api.nvim_create_augroup("RefArrows", {})
local arrows_on = false
api.nvim_create_user_command("RefArrows", function()
    arrows_on = not arrows_on
    api.nvim_clear_autocmds({ group = arrows_group })
    clear_arrows()
    if arrows_on then
        if vim.env.TMUX then vim.fn.system({ "tmux", "set", "-p", "allow-passthrough", "on" }) end
        api.nvim_create_autocmd("CursorHold", { group = arrows_group, callback = draw_arrows })
        api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "WinScrolled", "BufLeave", "FocusLost", "VimLeavePre", "VimResized" },
            { group = arrows_group, callback = clear_arrows })
        draw_arrows()
    end
end, {})
vim.keymap.set("n", "<leader>vra", "<cmd>RefArrows<cr>", { desc = "Toggle reference arrows" })

-- brainrot: real video in a floating mpv window that stays on its workspace (toggle)
-- video comes from subway-surfers.nvim's download
local rot
local function hypr_place(pid, prev, tries)
    vim.defer_fn(function()
        local ok, clients = pcall(vim.json.decode, vim.fn.system({ "hyprctl", "clients", "-j" }))
        if not (ok and vim.iter(clients):any(function(c) return c.pid == pid end)) then
            if tries > 0 then hypr_place(pid, prev, tries - 1) end
            return
        end
        local mon = vim.iter(vim.json.decode(vim.fn.system({ "hyprctl", "monitors", "-j" })))
            :find(function(m) return m.focused end)
        local mw, mh = mon.width / mon.scale, mon.height / mon.scale
        local w, h = math.floor(mw * 0.22), math.floor(mh * 0.45)
        local x, y = mon.x + math.floor(mw - w - 20), mon.y + 60
        local win = "pid:" .. pid
        vim.fn.system({ "hyprctl", "--batch", table.concat({
            "dispatch setfloating " .. win,
            ("dispatch resizewindowpixel exact %d %d,%s"):format(w, h, win),
            ("dispatch movewindowpixel exact %d %d,%s"):format(x, y, win),
            prev and ("dispatch focuswindow address:" .. prev) or "",
        }, " ; ") })
    end, 100)
end
api.nvim_create_user_command("Brainrot", function()
    if rot then
        rot:kill(15)
        rot = nil
        return
    end
    local file = vim.fn.glob(vim.fn.stdpath("data") .. "/subway-surfers.nvim/*.mp4", false, true)[1]
    if not file then
        return vim.notify("No video yet, run :SubwaySurfers download", vim.log.levels.WARN)
    end
    local prev
    if vim.env.HYPRLAND_INSTANCE_SIGNATURE then
        local ok, active = pcall(vim.json.decode, vim.fn.system({ "hyprctl", "activewindow", "-j" }))
        prev = ok and active.address or nil
    end
    rot = vim.system({
        "mpv", "--loop", "--no-audio", "--ontop", "--no-border", "--force-window=immediate",
        "--title=nvim-brainrot", "--geometry=22%x45%-20+60", file,
    }, {}, function() rot = nil end)
    -- Hyprland ignores --geometry for tiled windows, so float just this mpv window at runtime
    if vim.env.HYPRLAND_INSTANCE_SIGNATURE then hypr_place(rot.pid, prev, 30) end
end, {})
vim.keymap.set("n", "<leader>ob", "<cmd>Brainrot<cr>", { desc = "Brainrot video (toggle)" })

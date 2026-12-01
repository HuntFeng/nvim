-- Register image filetypes
vim.filetype.add({
    extension = {
        png = "image",
        jpg = "image",
        jpeg = "image",
    },
})

local image_group = vim.api.nvim_create_augroup(
    "ImageViewer",
    { clear = true }
)

-- buf -> image id (false while the buffer is tracked but not displayed)
local images = {}
-- buf -> { data = <png bytes>, w = <px>, h = <px> } (w/h nil if unknown)
local sources = {}

-- Pixel dimensions of a PNG or JPEG blob, or nil if they can't be found.
local function image_size(data)
    -- PNG: width/height are big-endian u32 in the IHDR chunk
    if data:sub(1, 8) == "\137PNG\r\n\26\n" and #data >= 24 then
        local function u32(i)
            local a, b, c, d = data:byte(i, i + 3)
            return ((a * 256 + b) * 256 + c) * 256 + d
        end
        return u32(17), u32(21)
    end
    -- JPEG: walk the segments until a SOFn marker
    if data:sub(1, 2) == "\255\216" then
        local i = 3
        while i + 8 <= #data do
            if data:byte(i) ~= 0xFF then
                return nil
            end
            local marker = data:byte(i + 1)
            local len = data:byte(i + 2) * 256 + data:byte(i + 3)
            if marker >= 0xC0 and marker <= 0xCF
                and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC then
                local h = data:byte(i + 5) * 256 + data:byte(i + 6)
                local w = data:byte(i + 7) * 256 + data:byte(i + 8)
                return w, h
            end
            i = i + 2 + len
        end
    end
    return nil
end

-- Size of one terminal cell in pixels, as { w, h }.
-- The TUI runs Nvim as an `--embed` child without a tty, so ask the parent's
-- terminal via ioctl(TIOCGWINSZ). Falls back to the common 1:2 cell shape.
local cell_size
local function get_cell_size()
    if cell_size then
        return cell_size
    end
    cell_size = { w = 1, h = 2 }

    local ok, ffi = pcall(require, "ffi")
    if not ok or vim.fn.has("linux") == 0 then
        return cell_size
    end
    pcall(ffi.cdef, [[
        struct nvim_image_winsize {
            unsigned short ws_row, ws_col, ws_xpixel, ws_ypixel;
        };
        int ioctl(int fd, unsigned long request, ...);
    ]])
    local TIOCGWINSZ = 0x5413
    local ws = ffi.new("struct nvim_image_winsize")
    for _, path in ipairs({
        "/proc/" .. vim.uv.os_getppid() .. "/fd/0",
        "/dev/tty",
    }) do
        local fd = vim.uv.fs_open(path, "r", 0)
        if fd then
            local res = ffi.C.ioctl(fd, TIOCGWINSZ, ws)
            vim.uv.fs_close(fd)
            if res == 0 and ws.ws_xpixel > 0 and ws.ws_ypixel > 0
                and ws.ws_col > 0 and ws.ws_row > 0 then
                cell_size = {
                    w = ws.ws_xpixel / ws.ws_col,
                    h = ws.ws_ypixel / ws.ws_row,
                }
                break
            end
        end
    end
    return cell_size
end

local function clear(buf)
    if images[buf] then
        vim.ui.img.del(images[buf])
        images[buf] = false
    end
end

-- Screen geometry for the image of `buf` inside `win`, in cells.
-- vim.ui.img positions are relative to the whole screen, not the window,
-- so the window's own offset has to be added. The image is scaled so that
-- it fits entirely in the window, limited by whichever side is larger
-- relative to the window, and centered on the other axis.
local function geometry(buf, win)
    local info = vim.fn.getwininfo(win)[1]
    local row = info.winrow + info.winbar
    local col = info.wincol + info.textoff
    local win_w = math.max(info.width - info.textoff, 1)
    local win_h = math.max(info.height - info.winbar, 1)

    local opts = { row = row, col = col, zindex = 50 }
    local src = sources[buf]
    if not (src and src.w and src.h and src.w > 0 and src.h > 0) then
        -- Unknown size: fill the width, terminal keeps the aspect ratio
        opts.width = win_w
        return opts
    end

    -- Image size measured in cells
    local cell = get_cell_size()
    local img_w = src.w / cell.w
    local img_h = src.h / cell.h

    -- Only one dimension is passed so the terminal keeps the aspect ratio;
    -- the other is computed just for centering.
    if img_w / img_h >= win_w / win_h then
        local h = math.max(math.floor(img_h * win_w / img_w), 1)
        opts.width = win_w
        opts.row = row + math.floor((win_h - h) / 2)
    else
        local w = math.max(math.floor(img_w * win_h / img_h), 1)
        opts.height = win_h
        opts.col = col + math.floor((win_w - w) / 2)
    end
    return opts
end

-- Draw, move/resize, or remove the image for `buf` depending on whether
-- the buffer is visible in the current tabpage.
local function render(buf)
    if images[buf] == nil then
        return
    end
    if not vim.api.nvim_buf_is_valid(buf) then
        clear(buf)
        images[buf] = nil
        sources[buf] = nil
        return
    end

    local win = vim.fn.bufwinid(buf)
    if win == -1 then
        clear(buf)
        return
    end

    -- Hide the gutter in every window showing this buffer. The `[0]` scope
    -- is `:setlocal`, so the values stay tied to this buffer in this window
    -- and other windows/buffers keep their own settings.
    for _, w in ipairs(vim.fn.win_findbuf(buf)) do
        vim.wo[w][0].number = false
        vim.wo[w][0].relativenumber = false
        vim.wo[w][0].signcolumn = "no"
    end

    local opts = geometry(buf, win)
    if images[buf] then
        -- Skip the escape sequence if nothing changed
        local cur = vim.ui.img.get(images[buf])
        if cur
            and cur.row == opts.row
            and cur.col == opts.col
            and cur.width == opts.width
            and cur.height == opts.height then
            return
        end
        -- Switching between width- and height-limited would otherwise leave
        -- the old dimension set, so send a fresh placement instead
        if cur and (cur.width ~= nil) ~= (opts.width ~= nil) then
            clear(buf)
        else
            vim.ui.img.set(images[buf], opts)
            return
        end
    end
    if not sources[buf] then
        return
    end
    images[buf] = vim.ui.img.set(sources[buf].data, opts)
end

local function render_all()
    for buf in pairs(images) do
        render(buf)
    end
end

vim.api.nvim_create_autocmd("FileType", {
    group = image_group,
    pattern = "image",
    callback = function(ev)
        local buf = ev.buf

        vim.schedule(function()
            if not vim.api.nvim_buf_is_valid(buf) then
                return
            end

            -- Clear binary content
            vim.bo[buf].modifiable = true
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
            vim.bo[buf].modifiable = false
            vim.bo[buf].modified = false

            -- Flush the redraw of the now-empty buffer before placing the
            -- image. Terminals that tie images to cells (e.g. WezTerm) erase
            -- the image wherever Nvim repaints text afterwards.
            vim.cmd.redraw()

            -- Drop any previous image (e.g. on :edit) and draw a fresh one
            clear(buf)
            local path = vim.api.nvim_buf_get_name(buf)
            if vim.fn.filereadable(path) == 1 then
                local data = vim.fn.readblob(path)
                local w, h = image_size(data)
                sources[buf] = { data = data, w = w, h = h }
            else
                sources[buf] = nil
            end
            images[buf] = false
            render(buf)
        end)
    end,
})

-- Keep images in sync with the window layout: resizes, splits opening or
-- closing, tab switches, and image buffers being shown or hidden.
vim.api.nvim_create_autocmd(
    {
        "WinResized",
        "VimResized",
        "WinNew",
        "WinClosed",
        "TabEnter",
        "BufWinEnter",
        "BufWinLeave",
    },
    {
        group = image_group,
        callback = function(ev)
            -- The font size may have changed along with the terminal size
            if ev.event == "VimResized" then
                cell_size = nil
            end
            if next(images) ~= nil then
                -- Wait for the layout to settle before measuring windows
                vim.schedule(render_all)
            end
        end,
    }
)

vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
    group = image_group,
    callback = function(ev)
        clear(ev.buf)
        images[ev.buf] = nil
        sources[ev.buf] = nil
    end,
})

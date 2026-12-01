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

local function clear(buf)
    if images[buf] then
        vim.ui.img.del(images[buf])
        images[buf] = false
    end
end

-- Screen geometry of the text area of `win`, in cells.
-- vim.ui.img positions are relative to the whole screen, not the window,
-- so the window's own offset has to be added.
local function geometry(win)
    local info = vim.fn.getwininfo(win)[1]
    return {
        row = info.winrow + info.winbar,
        col = info.wincol + info.textoff,
        width = math.max(info.width - info.textoff, 1),
        -- height is left unset so the terminal keeps the aspect ratio
        zindex = 50,
    }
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

    local opts = geometry(win)
    if images[buf] then
        -- Skip the escape sequence if nothing changed
        local cur = vim.ui.img.get(images[buf])
        if cur
            and cur.row == opts.row
            and cur.col == opts.col
            and cur.width == opts.width then
            return
        end
        vim.ui.img.set(images[buf], opts)
    else
        local path = vim.api.nvim_buf_get_name(buf)
        if vim.fn.filereadable(path) == 0 then
            return
        end
        images[buf] = vim.ui.img.set(vim.fn.readblob(path), opts)
    end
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
        callback = function()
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
    end,
})

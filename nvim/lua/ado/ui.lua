-- Rendering helpers: telescope picker, floating scratch window, quickfix list.
local M = {}

local ns = vim.api.nvim_create_namespace("ado")

--- Open a telescope picker (falls back to a quickfix list without telescope).
--- <CR> is mapped buffer-locally per picker, so other pickers are unaffected.
---@param opts { prompt: string, items: table[], on_choice?: fun(item: table), actions?: table<string, fun(item: table)> }
function M.pick(opts)
	opts = opts or {}
	local items = opts.items or {}
	local ok = pcall(require, "telescope")
	if not ok then
		M.quickfix(opts.prompt or "ado", items)
		return
	end

	local actions = require("telescope.actions")
	local action_state = require("telescope.actions.state")
	local conf = require("telescope.config").values
	local finders = require("telescope.finders")
	local pickers = require("telescope.pickers")

	pickers.new(opts, {
		prompt_title = opts.prompt or "ado",
		finder = finders.new_table({
			results = items,
			entry_maker = function(entry)
				return { value = entry, ordinal = entry.text or "", display = entry.text or "" }
			end,
		}),
		sorter = conf.generic_sorter(opts),
		attach_mappings = function(prompt_bufnr, map)
			local function choose()
				local entry = action_state.get_selected_entry()
				actions.close(prompt_bufnr)
				if entry and opts.on_choice then
					opts.on_choice(entry.value)
				end
			end
			map("i", "<CR>", choose)
			map("n", "<CR>", choose)
			for key, fn in pairs(opts.actions or {}) do
				map("i", key, function()
					local entry = action_state.get_selected_entry()
					actions.close(prompt_bufnr)
					if entry then
						fn(entry.value)
					end
				end)
				map("n", key, function()
					local entry = action_state.get_selected_entry()
					actions.close(prompt_bufnr)
					if entry then
						fn(entry.value)
					end
				end)
			end
			return true
		end,
	}):find()
end

--- Centered floating scratch window.
---@param title string|nil
---@param lines string[]
---@param opts? { on_line?: fun(lnum: integer, close: fun()), keymaps?: table<string, fun()>, extmarks?: table[], width?: integer, min_height?: integer, wrap?: boolean }
---@return integer bufnr, integer winid
function M.float(title, lines, opts)
	opts = opts or {}
	lines = lines or {}
	-- default width mirrors telescope's picker layout: 80% of the editor
	local width = math.min(opts.width or math.floor(vim.o.columns * 0.8), math.max(vim.o.columns - 4, 20))
	local height = math.min(math.max(#lines + 2, opts.min_height or 8), math.max(vim.o.lines - 4, 5))
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false

	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		row = math.floor((vim.o.lines - height) / 2),
		col = math.floor((vim.o.columns - width) / 2),
		width = width,
		height = height,
		border = "rounded",
		title = title and (" " .. title .. " ") or nil,
		title_pos = "center",
	})
	if opts.wrap == false then
		vim.wo[win].wrap = false
	end

	local function close()
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end

	vim.keymap.set("n", "q", close, { buffer = buf, nowait = true, desc = "ado: close" })
	vim.keymap.set("n", "<Esc>", close, { buffer = buf, nowait = true, desc = "ado: close" })
	if opts.on_line then
		vim.keymap.set("n", "<CR>", function()
			opts.on_line(vim.api.nvim_win_get_cursor(win)[1], close)
		end, { buffer = buf, desc = "ado: act on line" })
	end
	for key, fn in pairs(opts.keymaps or {}) do
		vim.keymap.set("n", key, fn, { buffer = buf, nowait = true })
	end
	for _, m in ipairs(opts.extmarks or {}) do
		if m.row >= 1 and m.row <= #lines then
			local line = vim.api.nvim_buf_get_lines(buf, m.row - 1, m.row, false)[1] or ""
			local col = math.max(0, math.min(m.col, #line))
			vim.api.nvim_buf_set_extmark(buf, ns, m.row - 1, col, {
				end_col = math.min(m.col + m.len, #line),
				hl_group = m.group,
			})
		end
	end

	return buf, win
end

--- Populate the quickfix list from items (strings or {text = ...}).
function M.quickfix(title, items)
	local qf = {}
	for _, it in ipairs(items or {}) do
		local text = type(it) == "string" and it or (it.text or tostring(it))
		local itype = type(it) == "table" and it.type or nil
		qf[#qf + 1] = { text = text, type = itype }
	end
	vim.fn.setqflist({}, " ", { title = title or "ado", items = qf })
	vim.cmd("copen")
end

return M
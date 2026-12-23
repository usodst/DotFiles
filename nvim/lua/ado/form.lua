-- Text layout engine for the web-form-style work item view (ado/boards.lua).
-- Columns are composed as padded text rows inside a single float buffer; all
-- highlight ranges are tracked as byte offsets so extmarks line up exactly.
local M = {}

--- Column-width fractions for the current editor width: 3 columns on wide
--- terminals, 2 on medium, 1 stacked when narrow.
---@return number[]
function M.profile()
	local cols = vim.o.columns
	if cols >= 120 then
		return { 0.5, 0.25, 0.25 }
	end
	if cols >= 80 then
		return { 0.65, 0.35 }
	end
	return { 1.0 }
end

--- Integer byte widths for a fraction profile against a content width W.
--- The first column absorbs the rounding remainder so the rows sum to W.
---@param frac number[]
---@param W integer
---@return integer[]
function M.widths(frac, W)
	local out, sum = {}, 0
	for i, f in ipairs(frac) do
		local w = math.floor(W * f)
		out[i] = w
		sum = sum + w
	end
	if out[1] then
		out[1] = out[1] + (W - sum)
	end
	return out
end

local function continuation(b)
	return b ~= nil and b >= 0x80 and b < 0xC0
end

--- Split s into head/tail at the first UTF-8 boundary at or before w bytes.
local function cut_utf8(s, w)
	local i = math.min(w, #s)
	while i > 1 and continuation(s:byte(i + 1)) do
		i = i - 1
	end
	return s:sub(1, i), s:sub(i + 1)
end

--- Word-aware hard wrap to w bytes per line; "\n" in s forces breaks.
--- Oversized words are hard-split on UTF-8 boundaries.
---@param s string|nil
---@param w integer|nil
---@return string[]
function M.hwrap(s, w)
	local out = {}
	for _, para in ipairs(M.paras(s or "")) do
		if not w or w < 4 then
			out[#out + 1] = para
		else
			local cur = nil
			for word in para:gmatch("%S+") do
				while #word > w do
					local head = cut_utf8(word, w)
					if cur then
						out[#out + 1] = cur
					end
					out[#out + 1] = head
					cur = nil
					word = word:sub(#head + 1)
				end
				if cur == nil then
					cur = word
				elseif #cur + 1 + #word <= w then
					cur = cur .. " " .. word
				else
					out[#out + 1] = cur
					cur = word
				end
			end
			if cur then
				out[#out + 1] = cur
			end
			if para == "" then
				out[#out + 1] = ""
			end
		end
	end
	if #out == 0 then
		out[1] = ""
	end
	return out
end

--- Split a string on newlines (always at least one entry).
---@param s string|nil
---@return string[]
function M.paras(s)
	local out = {}
	s = s or ""
	local start = 1
	while true do
		local a = s:find("\n", start, true)
		if not a then
			out[#out + 1] = s:sub(start)
			break
		end
		out[#out + 1] = s:sub(start, a - 1)
		start = a + 1
	end
	return out
end

--- Pad a string to w bytes (no-op when it is already wider).
---@param s string|nil
---@param w integer
---@return string
function M.pad(s, w)
	s = s or ""
	if #s >= w then
		return s
	end
	return s .. string.rep(" ", w - #s)
end

--- Horizontal rule under a section heading. One byte shorter than the column
--- so composed columns keep a visible gap between their rules.
---@param w integer
---@return string
function M.rule(w)
	return string.rep("─", math.max(1, (w or 0) - 1))
end

--- Join {text, group} segments into one line, tracking highlight byte ranges.
---@param parts table[]
---@return string line, table[] hls {{col, len, group}}
function M.join_segments(parts)
	local out, hls, col = {}, {}, 0
	for _, p in ipairs(parts) do
		out[#out + 1] = p[1] or ""
		if p[2] and #p[1] > 0 then
			hls[#hls + 1] = { col = col, len = #p[1], group = p[2] }
		end
		col = col + #(p[1] or "")
	end
	return table.concat(out), hls
end

--- Compose per-column line lists into padded rows: row r of column i lands on
--- the same composed line, keeping the columns aligned even when cells wrap.
---@param columns string[][]
---@param widths integer[]
---@param sep string|nil inserted between columns (e.g. " " gutter)
---@return string[]
function M.compose(columns, widths, sep)
	local height = 0
	for _, col in ipairs(columns) do
		height = math.max(height, #col)
	end
	local rows = {}
	for r = 1, height do
		local parts = {}
		for i, col in ipairs(columns) do
			parts[#parts + 1] = M.pad(col[r] or "", widths[i] or 0)
		end
		rows[#rows + 1] = table.concat(parts, sep or "")
	end
	return rows
end

--- Strip ^A/^B bold sentinels from lines in place, recording the highlighted
--- spans (the web form's bold lead-ins like "Vanta test:").
---@param lines string[] (mutated)
---@param group string
---@return table[] hls {{row, col, len, group}} (row is 1-based within lines)
function M.unbold(lines, group)
	local hls = {}
	for i, ln in ipairs(lines) do
		if ln:find("\1", 1, true) or ln:find("\2", 1, true) then
			local out, col, j = {}, 0, 1
			while j <= #ln do
				local c = ln:sub(j, j)
				if c == "\1" then
					local b = ln:find("\2", j + 1, true)
					if b then
						out[#out + 1] = ln:sub(j + 1, b - 1)
						hls[#hls + 1] = { row = i, col = col, len = b - j - 1, group = group }
						col = col + (b - j - 1)
						j = b + 1
					else
						j = j + 1 -- lone sentinel: drop
					end
				elseif c == "\2" then
					j = j + 1 -- lone sentinel: drop
				else
					local k = j
					while k <= #ln do
						local kc = ln:sub(k, k)
						if kc == "\1" or kc == "\2" then
							break
						end
						k = k + 1
					end
					out[#out + 1] = ln:sub(j, k - 1)
					col = col + (k - j)
					j = k
				end
			end
			lines[i] = table.concat(out)
		end
	end
	return hls
end

return M
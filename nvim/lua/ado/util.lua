-- Shared helpers for the ado (Azure DevOps) integration.
local M = {}

--- Split a user-command argument string into arguments, honoring "quoted
--- sections" and backslash escapes. Neovim inserts completion words verbatim
--- into the command line, so completion words containing spaces are quoted by
--- completion_word() and unquoted here.
---@param s string|nil
---@return string[]
function M.parse_args(s)
	local args = {}
	local buf = {}
	local has_word = false
	s = s or ""
	local i, n = 1, #s
	while i <= n do
		local c = s:sub(i, i)
		if c == "\\" and i < n then
			buf[#buf + 1] = s:sub(i + 1, i + 1)
			has_word = true
			i = i + 2
		elseif c == '"' then
			i = i + 1
			while i <= n do
				local d = s:sub(i, i)
				if d == "\\" and i < n then
					buf[#buf + 1] = s:sub(i + 1, i + 1)
					has_word = true
					i = i + 2
				elseif d == '"' then
					i = i + 1 -- closing quote: ends the quoted section
					break
				else
					buf[#buf + 1] = d
					has_word = true
					i = i + 1
				end
			end
		elseif c:match("%s") then
			if has_word then
				args[#args + 1] = table.concat(buf)
				buf, has_word = {}, false
			end
			i = i + 1
		else
			buf[#buf + 1] = c
			has_word = true
			i = i + 1
		end
	end
	if has_word then
		args[#args + 1] = table.concat(buf)
	end
	return args
end

---@param s string|nil
---@return string|nil
function M.urldecode(s)
	if not s then
		return nil
	end
	return (s:gsub("%%(%x%x)", function(h)
		return string.char(tonumber(h, 16))
	end))
end

---@param s string|nil
---@return string
function M.urlencode(s)
	if not s then
		return ""
	end
	return (s:gsub("([^%w%.%-_~])", function(c)
		return string.format("%%%02X", c:byte())
	end))
end

--- Display name of an organization, from its URL.
---@param org string|nil
---@return string|nil
function M.org_name(org)
	if not org or org == "" then
		return nil
	end
	local name = org:match("^https?://dev%.azure%.com/([^/]+)")
	if name then
		return name
	end
	name = org:match("^https?://([^%.]+)%.visualstudio%.com")
	if name then
		return name
	end
	return org:gsub("/+$", ""):match("([^/]+)$")
end

--- Case-insensitive filter for completion candidates; prefix matches first.
---@param words string[]
---@param lead string|nil
---@return string[]
function M.filter_words(words, lead)
	if lead == nil or lead == "" then
		return words
	end
	local lower = lead:lower()
	local pref, rest = {}, {}
	for _, w in ipairs(words) do
		local lw = w:lower()
		if vim.startswith(lw, lower) then
			pref[#pref + 1] = w
		elseif lw:find(lower, 1, true) then
			rest[#rest + 1] = w
		end
	end
	table.sort(pref)
	table.sort(rest)
	local out = {}
	for _, w in ipairs(pref) do
		if #out < 500 then
			out[#out + 1] = w
		end
	end
	for _, w in ipairs(rest) do
		if #out < 500 then
			out[#out + 1] = w
		end
	end
	return out
end

--- Completion word form: quoted when the word contains whitespace or quotes,
--- because Neovim inserts completion words verbatim into the command line.
function M.completion_word(word)
	if word:find('[%s"\\]') then
		return '"' .. (word:gsub('[\\"]', "\\%0")) .. '"'
	end
	return word
end

function M.truncate(s, n)
	if s == nil then
		return ""
	end
	s = tostring(s)
	if #s <= n then
		return s
	end
	return s:sub(1, n - 1) .. "…"
end

--- Render a work item field value for display. Identity fields (AssignedTo,
--- CreatedBy, …) arrive as objects; render them as "Name <unique-name>".
function M.field_text(value)
	if value == nil then
		return ""
	end
	if type(value) == "table" then
		if value.displayName or value.uniqueName or value.name then
			local name = value.displayName or value.name or ""
			local upn = value.uniqueName
			if name ~= "" and upn and upn ~= "" then
				return name .. " <" .. upn .. ">"
			end
			if name ~= "" then
				return name
			end
			return upn or ""
		end
		local parts = {}
		for _, v in ipairs(value) do
			local s = M.field_text(v)
			if s ~= "" then
				parts[#parts + 1] = s
			end
		end
		if #parts > 0 then
			return table.concat(parts, ", ")
		end
		return ""
	end
	return tostring(value)
end

--- Strip HTML markup from a string and decode common entities. Work item
--- discussion comments arrive with format "html"; <br>/closing block tags
--- become newlines, everything else is dropped.
---@param s any
---@return string
function M.strip_html(s)
	if s == nil then
		return ""
	end
	s = tostring(s)
	s = s:gsub("<%s*br%s*/?%s*>", "\n")
	s = s:gsub("</%s*[a-zA-Z][^<>]*>", "\n")
	s = s:gsub("<[^<>]*>", "")
	local named = {
		["&lt;"] = "<",
		["&gt;"] = ">",
		["&quot;"] = '"',
		["&apos;"] = "'",
		["&#39;"] = "'",
		["&nbsp;"] = " ",
	}
	s = s:gsub("&[%w#]+;", function(entity)
		if named[entity] then
			return named[entity]
		end
		local num = entity:match("^&#(%d+);$")
		if num then
			local ok, ch = pcall(utf8.char, tonumber(num))
			if ok then
				return ch
			end
		end
		return entity
	end)
	-- &amp; last so "&amp;lt;" decodes to "&lt;" and not "<"
	s = s:gsub("&amp;", "&")
	return s
end

--- Split a string on a plain separator (no magic/pattern characters).
---@return string[]
function M.split(s, sep)
	local parts = {}
	local pos = 1
	while true do
		local a, b = s:find(sep, pos, true)
		if not a then
			parts[#parts + 1] = s:sub(pos)
			break
		end
		parts[#parts + 1] = s:sub(pos, a - 1)
		pos = b + 1
	end
	return parts
end

return M
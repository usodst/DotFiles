-- Shared helpers for the ado (Azure DevOps) integration.
local M = {}

-- Inline HTML tags: their closing tags vanish instead of becoming newlines.
local INLINE_TAGS = {
	b = true,
	strong = true,
	i = true,
	em = true,
	a = true,
	span = true,
	code = true,
	font = true,
	u = true,
	s = true,
	small = true,
}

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
--- become newlines, everything else is dropped. With opts.bold, <b>/<strong>
--- spans are wrapped in ^A/^B sentinels for the renderer to highlight.
---@param s any
---@param opts? { bold?: boolean }
---@return string
function M.strip_html(s, opts)
	if s == nil then
		return ""
	end
	s = tostring(s)
	if opts and opts.bold then
		s = s:gsub("<%s*[bB]%s*>", "\1")
		s = s:gsub("<%s*[sS]%s*[tT]%s*[rR]%s*[oO]%s*[nN]%s*>", "\1")
		s = s:gsub("</%s*[bB]%s*>", "\2")
		s = s:gsub("</%s*[sS]%s*[tT]%s*[rR]%s*[oO]%s*[nN]%s*>", "\2")
	end
	s = s:gsub("<%s*br%s*/?%s*>", "\n")
	s = s:gsub("</%s*([a-zA-Z][a-zA-Z0-9]*)%s*>", function(name)
		return INLINE_TAGS[name:lower()] and "" or "\n"
	end)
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

--- Collect identity GUID → display name pairs from ADO mention markup:
--- <a … data-vss-mention="version:2.0,GUID">@Name</a>.
---@param s string|nil
---@param map table<string, string> (mutated)
function M.collect_mentions(s, map)
	for guid, name in tostring(s or ""):gmatch('data%-vss%-mention="[^"]*,([0-9a-fA-F][0-9a-fA-F-]*)"%s*>%s*@?([^<]+)<') do
		local n = name:gsub("^%s+", ""):gsub("%s+$", "")
		if n ~= "" then
			map[guid:lower()] = n
		end
	end
end

--- Resolve text-format mention markers ("@<guid>") against a map collected
--- from the same work item's HTML anchors. Unresolved GUIDs fall back to a
--- truncated GUID so the mention is never silently swallowed.
---@param s string|nil
---@param map table<string, string>|nil
---@return string
function M.expand_mentions(s, map)
	s = tostring(s or "")
	if not map then
		return s
	end
	return (s:gsub("@<([0-9a-fA-F-]+)>", function(guid)
		local name = map[guid:lower()]
		if name then
			return "@" .. name
		end
		return "@" .. guid:sub(1, 8)
	end))
end

--- Offset (seconds) between the local timezone and UTC, derived from "now".
local function utc_offset()
	local now = os.time()
	return os.time(os.date("*t", now)) - os.time(os.date("!*t", now))
end

--- Epoch seconds for a UTC wall-clock struct (e.g. from an ISO timestamp).
---@param t table os.date()-style struct with isdst=false
---@return integer
function M.utc_epoch(t)
	return os.time(t) + utc_offset()
end

--- Humanize an ISO-8601 timestamp relative to now: "3h ago", "Yesterday",
--- "Dec 1", … (the web form's "Updated by …: 3h ago" style).
---@param s string|nil
---@return string
function M.rel_time(s)
	if s == nil or s == "" then
		return ""
	end
	s = tostring(s)
	local y, mo, d, h, mi = s:match("^(%d+)%-(%d+)%-(%d+)[Tt](%d+):(%d+)")
	if not y then
		return s
	end
	local t = {
		year = tonumber(y),
		month = tonumber(mo),
		day = tonumber(d),
		hour = tonumber(h or 0),
		min = tonumber(mi or 0),
		sec = 0,
		isdst = false,
	}
	local epoch = M.utc_epoch(t)
	local diff = os.time() - epoch
	if diff < 60 then
		return "just now"
	end
	if diff < 3600 then
		return math.floor(diff / 60) .. "m ago"
	end
	if diff < 86400 then
		return math.floor(diff / 3600) .. "h ago"
	end
	local dt = os.date("*t", epoch)
	if dt.year == tonumber(y) and tonumber(y) == os.date("*t").year then
		return os.date("%b", epoch) .. " " .. dt.day
	end
	return os.date("%b", epoch) .. " " .. dt.day .. " " .. dt.year
end

local STATE_HL = {
	["new"] = "DiagnosticInfo",
	["in progress"] = "DiagnosticInfo",
	["active"] = "DiagnosticInfo",
	["committed"] = "DiagnosticInfo",
	["resolved"] = "AdoPass",
	["done"] = "AdoPass",
	["approved"] = "AdoPass",
	["validated"] = "AdoPass",
	["closed"] = "AdoMuted",
	["removed"] = "AdoFail",
}

--- Highlight group for a work item state name (the colored dot in the form).
---@param state string|nil
---@return string
function M.state_hl(state)
	return STATE_HL[tostring(state or ""):lower()] or "AdoMuted"
end

--- Initials for an identity display name ("Alex Egana <x@y>" → "AE").
---@param name string|nil
---@return string
function M.initials(name)
	name = tostring(name or ""):gsub("<[^<>]*>", "")
	local parts = {}
	for word in name:gmatch("%a+") do
		parts[#parts + 1] = word:sub(1, 1):upper()
	end
	return table.concat(parts, ""):sub(1, 2)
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
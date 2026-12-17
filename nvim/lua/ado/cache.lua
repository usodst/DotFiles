-- Simple TTL cache for ADO data, keyed by (source, key).
local M = {}

local store = {} ---@type table<string, table<string, { data: any, ts: integer }>>

local ttls = {
	pipelines = 300,
	repos = 300,
	branches = 120,
	commits = 30,
	wi = 300,
	prs = 300,
	pipeparams = 300,
	types = 3600,
	me = 3600,
}

---@param source string
---@param key string|nil
---@return any|nil data -- nil when missing or expired
function M.get(source, key)
	local bucket = store[source]
	local entry = bucket and bucket[key or "*"]
	if not entry then
		return nil
	end
	local ttl = ttls[source] or 300
	if os.time() - entry.ts > ttl then
		return nil
	end
	return entry.data
end

function M.set(source, key, data)
	store[source] = store[source] or {}
	store[source][key or "*"] = { data = data, ts = os.time() }
end

--- Drop one cache source, or everything when source is nil.
function M.invalidate(source)
	if source then
		store[source] = nil
	else
		store = {}
	end
end

return M
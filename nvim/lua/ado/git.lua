-- Synchronous git helpers. Every call here is a local git command that
-- finishes in milliseconds, so blocking is fine; anything remote goes through
-- ado.client instead.
local util = require("ado.util")

local M = {}

---@param args string[]
---@param cwd string|nil
---@return string[]|nil out
---@return integer code
local function git(args, cwd)
	local cmd = cwd and { "git", "-C", cwd } or { "git" }
	vim.list_extend(cmd, args)
	local out = vim.fn.systemlist(cmd)
	return out, vim.v.shell_error
end

---@param cwd string|nil
---@return string|nil
function M.root(cwd)
	local out, code = git({ "rev-parse", "--show-toplevel" }, cwd)
	if code == 0 and out and out[1] and out[1] ~= "" then
		return out[1]
	end
	return nil
end

---@param cwd string|nil
---@return string|nil
function M.origin_url(cwd)
	local out, code = git({ "remote", "get-url", "origin" }, cwd)
	if code == 0 and out and out[1] and out[1] ~= "" then
		return out[1]
	end
	return nil
end

---@param cwd string|nil
---@return string|nil
function M.current_branch(cwd)
	local out, code = git({ "rev-parse", "--abbrev-ref", "HEAD" }, cwd)
	if code == 0 and out and out[1] then
		return out[1]
	end
	return nil
end

--- Parse an Azure DevOps git remote URL into org/project/repo. Supports
--- dev.azure.com, {org}.visualstudio.com (with and without DefaultCollection)
--- and the ssh.dev.azure.com v3 form.
---@param url string|nil
---@return table|nil { org: string, project: string, repo: string }
function M.parse_ado_remote(url)
	if not url then
		return nil
	end
	url = url:gsub("^%s+", ""):gsub("%s+$", ""):gsub("\r", "")
	local org, project, repo
	-- git@ssh.dev.azure.com:v3/{org}/{project}/{repo}
	org, project, repo = url:match("^git@ssh%.dev%.azure%.com:v3/([^/]+)/([^/]+)/([^/]+)$")
	if not org then
		-- https://{organization}@dev.azure.com/{org}/{project}/_git/{repo}
		org, project, repo = url:match("^https://[^/]+@dev%.azure%.com/([^/]+)/([^/]+)/_git/([^/]+)$")
	end
	if not org then
		-- https://dev.azure.com/{org}/{project}/_git/{repo}
		org, project, repo = url:match("^https://dev%.azure%.com/([^/]+)/([^/]+)/_git/([^/]+)$")
	end
	if org then
		project = util.urldecode(project)
	end
	if not org then
		-- https://{org}.visualstudio.com/DefaultCollection/{project}/_git/{repo}
		org, project, repo = url:match("^https://([^%.]+)%.visualstudio%.com/DefaultCollection/([^/]+)/_git/([^/]+)$")
	end
	if not org then
		-- https://{org}.visualstudio.com/{project}/_git/{repo}
		org, project, repo = url:match("^https://([^%.]+)%.visualstudio%.com/([^/]+)/_git/([^/]+)$")
	end
	if not org then
		return nil
	end
	return {
		org = "https://dev.azure.com/" .. org,
		project = util.urldecode(project),
		repo = util.urldecode(repo),
	}
end

--- Resolve a revision to a full commit sha. Returns nil when unresolvable.
---@param rev string|nil nil/empty means HEAD
---@return string|nil
function M.resolve_commit(rev, cwd)
	rev = rev
	if rev == nil or rev == "" then
		rev = "HEAD"
	end
	if rev:match("^%-") then
		return nil -- never let user input parse as a git flag
	end
	local out, code = git({ "rev-parse", "--verify", rev .. "^{commit}" }, cwd)
	if code == 0 and out and out[1] and out[1]:match("^%x+$") then
		return out[1]
	end
	return nil
end

function M.commit_exists(sha, cwd)
	if sha == nil or sha == "" then
		return false
	end
	local _, code = git({ "cat-file", "-e", sha .. "^{commit}" }, cwd)
	return code == 0
end

---@param sha string|nil
---@return integer|nil unix timestamp
function M.commit_time(sha, cwd)
	if not M.commit_exists(sha, cwd) then
		return nil
	end
	local out, code = git({ "show", "-s", "--format=%ct", sha }, cwd)
	if code == 0 and out and out[1] then
		return tonumber(out[1])
	end
	return nil
end

function M.commit_subject(sha, cwd)
	if not M.commit_exists(sha, cwd) then
		return nil
	end
	local out, code = git({ "show", "-s", "--format=%s", sha }, cwd)
	if code == 0 and out and out[1] then
		return out[1]
	end
	return nil
end

--- True when commit a is an ancestor of (or identical to) commit b.
--- Returns nil when either sha is not a valid local object.
function M.is_ancestor(a, b, cwd)
	if not M.commit_exists(a, cwd) or not M.commit_exists(b, cwd) then
		return nil
	end
	local _, code = git({ "merge-base", "--is-ancestor", a, b }, cwd)
	if code == 0 then
		return true
	end
	if code == 1 then
		return false
	end
	return nil
end

--- Recent commits of the current repo, newest first.
---@return table[] { sha: string, subject: string, reldate: string }
function M.log(limit)
	local root = M.root()
	if not root then
		return {}
	end
	local out, code = git({ "log", "--pretty=format:%h%x1f%s%x1f%cr", "-n", tostring(limit or 200) }, root)
	if code ~= 0 then
		return {}
	end
	local sep = string.char(31)
	local entries = {}
	for _, line in ipairs(out or {}) do
		local parts = util.split(line, sep)
		entries[#entries + 1] = {
			sha = parts[1] or "",
			subject = parts[2] or "",
			reldate = parts[3] or "",
		}
	end
	return entries
end

return M

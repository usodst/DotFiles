-- Ado: Azure DevOps commands for Neovim, backed by the Azure CLI
-- (az + azure-devops extension). Run :AdoHelp for the command reference.
--
-- Layout:
--   util.lua       shared helpers (arg parsing, urlencoding, filtering)
--   client.lua     async az runner + org/project context resolution
--   cache.lua      TTL caches backing completion
--   git.lua        synchronous local-git helpers
--   complete.lua   command-line completion sources
--   ui.lua         telescope picker / floating window / quickfix rendering
--   pipelines.lua  :AdoPipelines, :AdoPipelineRun, :AdoPipelineAudit, ...
--   boards.lua     :AdoWorkItem*, ...
--   repos.lua      :AdoRepos, :AdoPullRequest*, :AdoBranches

local util = require("ado.util")
local client = require("ado.client")
local cache = require("ado.cache")
local complete = require("ado.complete")
local ui = require("ado.ui")

local pipelines = require("ado.pipelines")
local boards = require("ado.boards")
local repos = require("ado.repos")

local M = {}

local function def(name, fn, opts)
	opts = opts or {}
	vim.api.nvim_create_user_command(name, function(t)
		fn(util.parse_args(t.args or ""))
	end, {
		nargs = "*",
		complete = opts.complete,
		desc = opts.desc,
	})
end

local function complete_pipelines(lead)
	return complete.pipelines(lead)
end

local function complete_wiids(lead)
	return complete.wiids(lead)
end

local function complete_prids(lead)
	return complete.prids(lead)
end

local function complete_repos(lead)
	return complete.repos(lead)
end

local function complete_commits(lead)
	return complete.commits(lead)
end

----------------------------------------------------------------------------
-- Global commands
----------------------------------------------------------------------------

local function cmd_login(_)
	client.run({ "login" }, {
		no_context = true,
		on_success = function()
			vim.notify("ado: logged in", vim.log.levels.INFO)
			client.invalidate_context()
		end,
	})
end

local function cmd_configure(_)
	local ctx = client.context()
	vim.ui.input({ prompt = "Organization (name or URL, empty to keep): ", default = ctx.org or "" }, function(org)
		if org == nil then
			return
		end
		vim.ui.input({ prompt = "Project (empty to keep): ", default = ctx.project or "" }, function(project)
			if project == nil then
				return
			end
			org = org:gsub("^%s+", ""):gsub("%s+$", "")
			project = project:gsub("^%s+", ""):gsub("%s+$", "")
			org = org ~= "" and client.normalize_org(org) or ctx.org
			project = project ~= "" and project or ctx.project
			if not org or not project then
				vim.notify("ado: need at least an organization", vim.log.levels.WARN)
				return
			end
			client.save_state({ org = org, project = project })
			client.invalidate_context()
			cache.invalidate(nil)
			-- mirror into the az CLI's own defaults so other tools agree
			client.run({ "devops", "configure", "-d", "organization=" .. org, "project=" .. project }, {
				no_context = true,
				on_success = function()
					vim.notify(string.format("ado: context set — org=%s project=%s", org, project), vim.log.levels.INFO)
				end,
			})
		end)
	end)
end

local function cmd_context(_)
	local ctx = client.context()
	if ctx.source == "none" then
		vim.notify("ado: no context — run :AdoConfigure (or open an Azure DevOps git repo)", vim.log.levels.WARN)
		return
	end
	local parts = { "org=" .. (ctx.org or "-"), "project=" .. (ctx.project or "-") }
	if ctx.repo then
		parts[#parts + 1] = "repo=" .. ctx.repo
	end
	parts[#parts + 1] = "source=" .. ctx.source
	vim.notify(table.concat(parts, "  "), vim.log.levels.INFO)
end

local function cmd_refresh(_)
	cache.invalidate(nil)
	client.invalidate_context()
	vim.notify("ado: caches cleared", vim.log.levels.INFO)
end

local HELP_LINES = {
	"Ado — Azure DevOps commands (backed by the az CLI + azure-devops extension)",
	"",
	"Global",
	"  :AdoLogin                sign in (az login)",
	"  :AdoConfigure             set org/project defaults (state file + az devops configure)",
	"  :AdoContext              show the effective org/project context",
	"  :AdoRefresh              clear all ado caches",
	"",
	"Pipelines",
	"  :AdoPipelines [filter]           browse pipelines (CR: details, C-r: run, C-o: web)",
	"  :AdoPipelineRun <name|id> [branch]   queue a run (prompts: branch, parameters, confirm)",
	"  :AdoPipelineShow <name|id>        pipeline details + recent runs",
	"  :AdoPipelineRuns [<name>]         recent runs (all pipelines, or one)",
	"  :AdoPipelineCancel <runId>         cancel a running build",
	"  :AdoPipelineOpen [<name>]          open pipeline(s) in the browser",
	"  :AdoPipelineAudit [<commit>]       per-pipeline ✓/✗/! audit vs. a commit (default HEAD)",
	"",
	"Boards",
	"  :AdoWorkItemList [wiql]        list work items (CR: details, C-o: web; default: assigned to me, open)",
	"  :AdoWorkItemShow <id>           web-style work item view (3-column layout)",
	"  :AdoWorkItemCreate              create a work item (type → title → description)",
	"  :AdoWorkItemUpdate <id>         update state / assigned-to / title",
	"  :AdoWorkItemComment <id> [text] add a discussion comment",
	"  :AdoWorkItemOpen <id>           open in the browser",
	"",
	"Repos",
	"  :AdoRepos                          browse repositories (CR: PRs, C-o: web)",
	"  :AdoPullRequestList [--mine] [--repo <name>] [--status <s>] [--top <n>]",
	"                                    (CR: PR details, C-o: web)",
	"  :AdoPullRequestShow <id>            PR details",
	"  :AdoPullRequestCreate [src] [tgt] [--repo <n>] [--draft] [--auto-complete]",
	"                                    (prompts: source/target branch, title, description, confirm)",
	"  :AdoPullRequestCheckout <id>        check out a PR's source branch (run in the repo)",
	"  :AdoPullRequestVote <id>            vote on a PR",
	"  :AdoPullRequestComplete <id>        complete/merge a PR (prompts: squash, delete branch, confirm)",
	"  :AdoBranches [repo]                 browse branches (CR: copy name)",
	"",
	"Context resolution: vim.g.ado_org/ado_project > Azure DevOps git remote > az CLI defaults > :AdoConfigure state.",
	"Names with spaces: quote them (:AdoPipelineRun \"Fab CI\") or use completion.",
	"",
	"q: close",
}

local function cmd_help(_)
	ui.float("Ado — command reference", HELP_LINES, {})
end

----------------------------------------------------------------------------

function M.setup()
	-- Highlight groups for audit marks and friends.
	vim.cmd("hi default link AdoPass DiagnosticOk")
	vim.cmd("hi default link AdoFail DiagnosticError")
	vim.cmd("hi default link AdoWarn DiagnosticWarn")
	vim.cmd("hi default link AdoMuted Comment")
	-- Web-form-style work item view (ado/form.lua layout)
	vim.cmd("hi default link AdoSection Title")
	vim.cmd("hi default link AdoRule WinSeparator")
	vim.cmd("hi default link AdoChip Type")
	vim.cmd("hi default link AdoLink DiagnosticInfo")
	vim.cmd("hi default AdoBold gui=bold cterm=bold")

	-- Global
	def("AdoLogin", cmd_login, { desc = "ado: sign in (az login)" })
	def("AdoConfigure", cmd_configure, { desc = "ado: set org/project defaults" })
	def("AdoContext", cmd_context, { desc = "ado: show current org/project context" })
	def("AdoRefresh", cmd_refresh, { desc = "ado: clear ado caches" })
	def("AdoHelp", cmd_help, { desc = "ado: command reference" })

	-- Pipelines
	def("AdoPipelines", pipelines.cmd_list, { complete = complete_pipelines, desc = "ado: browse pipelines" })
	def("AdoPipelineRun", pipelines.cmd_run, { complete = complete_pipelines, desc = "ado: queue a pipeline run" })
	def("AdoPipelineShow", pipelines.cmd_show, { complete = complete_pipelines, desc = "ado: pipeline details + recent runs" })
	def("AdoPipelineRuns", pipelines.cmd_runs, { complete = complete_pipelines, desc = "ado: recent pipeline runs" })
	def("AdoPipelineCancel", pipelines.cmd_cancel, { desc = "ado: cancel a running build" })
	def("AdoPipelineOpen", pipelines.cmd_open, { complete = complete_pipelines, desc = "ado: open pipeline in browser" })
	def("AdoPipelineAudit", pipelines.cmd_audit, { complete = complete_commits, desc = "ado: audit pipelines vs. a commit" })

	-- Boards
	def("AdoWorkItemList", boards.cmd_list, { desc = "ado: list work items (WIQL)" })
	def("AdoWorkItemShow", boards.cmd_show, { complete = complete_wiids, desc = "ado: show work item" })
	def("AdoWorkItemCreate", boards.cmd_create, { desc = "ado: create work item" })
	def("AdoWorkItemUpdate", boards.cmd_update, { complete = complete_wiids, desc = "ado: update work item" })
	def("AdoWorkItemComment", boards.cmd_comment, { complete = complete_wiids, desc = "ado: comment on work item" })
	def("AdoWorkItemOpen", boards.cmd_open, { complete = complete_wiids, desc = "ado: open work item in browser" })

	-- Repos
	def("AdoRepos", repos.cmd_repos, { desc = "ado: browse repositories" })
	def("AdoPullRequestList", repos.cmd_pr_list, { desc = "ado: list pull requests" })
	def("AdoPullRequestShow", repos.cmd_pr_show, { complete = complete_prids, desc = "ado: show pull request" })
	def("AdoPullRequestCreate", repos.cmd_pr_create, { desc = "ado: create pull request" })
	def("AdoPullRequestCheckout", repos.cmd_pr_checkout, { complete = complete_prids, desc = "ado: checkout PR source branch" })
	def("AdoPullRequestVote", repos.cmd_pr_vote, { complete = complete_prids, desc = "ado: vote on pull request" })
	def("AdoPullRequestComplete", repos.cmd_pr_complete, { complete = complete_prids, desc = "ado: complete/merge pull request" })
	def("AdoBranches", repos.cmd_branches, { complete = complete_repos, desc = "ado: browse branches" })

	if vim.fn.executable("az") ~= 1 then
		vim.notify("ado: Azure CLI (az) not found on PATH", vim.log.levels.WARN)
	end
end

return M
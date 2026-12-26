-- Python, from pdoc. python/pdoc_page.py does the work with the project's own Python.
local pages = require("peekdocs.pages")

local M = { client = "ty" }

local script = vim.api.nvim_get_runtime_file("python/pdoc_page.py", false)[1]
-- mise and uv read the settings of the folder they run in, so they run where a project's own can't apply
local options = { cwd = vim.fs.dirname(script) }

local function command(context, request)
	request.root = context.root
	request.paths = context.client.config.settings.ty.configuration.environment["extra-paths"]
	return { "mise", "x", "uv@0.13", "--", "uv", "run", "--quiet", "--script", script, vim.json.encode(request) }
end

function M.look_up(context, done)
	local targets = vim.tbl_map(function(location)
		local is_module = location.start.line == 0 and location.start.character == 0
		return { path = vim.uri_to_fname(location.uri), line = is_module and 0 or location.start.line + 1 }
	end, context.locations)
	local job = vim.system(command(context, { targets = targets }), vim.tbl_extend("force", options, { text = true }), vim.schedule_wrap(function(result)
		if result.code ~= 0 then
			done(nil, result.stderr)
			return
		end
		local item = vim.json.decode(result.stdout)
		item.title = item.module .. (item.name ~= "" and "." .. item.name or "")
		done(item)
	end))
	return function()
		job:kill("sigterm")
	end
end

function M.open(context, item)
	pages.open(context.root .. ":" .. item.module, command(context, { serve = item.module }), options, item.name ~= "" and "#" .. item.name or "")
end

return M

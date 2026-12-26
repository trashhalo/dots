-- Go, from go doc and its local documentation server
local pages = require("peekdocs.pages")
local symbols = require("peekdocs.symbols")

local M = { client = "gopls" }

-- go doc downloads a library's own dependencies when they're missing, which reading its documentation doesn't need
local offline = { GOPROXY = "off", GOTOOLCHAIN = "local" }

-- Stops the server and everything it started once stdin closes. A background job's stdin is /dev/null, hence the copy.
local until_stdin_closes = 'exec 3<&0; (cat <&3 >/dev/null; kill 0) & "$@"; kill 0'

-- What go doc calls a symbol, such as Client.Timeout, or nil for a local variable
local function name_of(path)
	-- go doc only knows a type's own fields and methods
	if not path or #path > 2 then
		return nil
	end
	return table.concat(vim.tbl_map(function(symbol)
		-- gopls writes methods as (*Client).Do
		return (symbol.name:gsub("^%(%*?([%w_]+)[^)]*%)", "%1"))
	end, path), ".")
end

local function is_package_clause(location)
	local lines = vim.fn.readfile(vim.uri_to_fname(location.uri), "", location.start.line + 1)
	return (lines[location.start.line + 1] or ""):match("^package%s") ~= nil
end

-- Calls back with the first location go doc can document, and its symbol, which is empty for a whole package
local function find_symbol(client, locations, callback, index)
	index = index or 1
	local location = locations[index]
	if not location then
		callback()
		return
	end
	if is_package_clause(location) then
		callback(location, "")
		return
	end
	client:request("textDocument/documentSymbol", { textDocument = { uri = location.uri } }, function(_, tree)
		local name = name_of(symbols.path_to(tree, location.start))
		if name then
			callback(location, name)
		else
			find_symbol(client, locations, callback, index + 1)
		end
	end)
end

-- The path a library's folder is imported by, or nil for the project's own code
local function import_path(directory, environment)
	local module = vim.fs.relpath(environment.GOMODCACHE, directory)
	if module then
		-- the module cache writes capitals as !c and puts the version after an @
		return (module:gsub("@[^/]+", ""):gsub("!(%l)", string.upper))
	end
	return vim.fs.relpath(vim.fs.joinpath(environment.GOROOT, "src"), directory) or directory:match("/vendor/(.+)$")
end

-- go doc's output as Markdown. It indents prose under a declaration by four spaces, but not a package's own prose.
local function to_markdown(output, is_package)
	local lines, in_code, closing, declarations = {}, false, nil, 0
	-- the header names the package, except that go doc leaves it out for package main
	local body = vim.trim((output:gsub("^package [^\n]*\n", "")))
	for _, line in ipairs(vim.split(body, "\n")) do
		local is_code = closing ~= nil or line:match(is_package and "^%l+ [%w(]" or "^%S") ~= nil
		if is_package and is_code and not closing then
			is_code = line:match("^func ") or line:match("^type ") or line:match("^var ") or line:match("^const ")
		end
		if is_code and not in_code then
			declarations = declarations + 1
			if declarations == (is_package and 1 or 2) then
				vim.list_extend(lines, { "## " .. (is_package and "Contents" or "Functions and methods"), "" })
			end
			table.insert(lines, "```go")
		elseif not is_code and in_code then
			table.insert(lines, "```")
		end
		in_code = is_code
		table.insert(lines, (is_code or is_package) and line or (line:gsub("^    ", "")))
		if closing and line == closing then
			closing = nil
		elseif is_code and not closing then
			closing = line:match("{$") and "}" or line:match("%($") and ")" or nil
		end
	end
	if in_code then
		table.insert(lines, "```")
	end
	return lines
end

function M.look_up(context, done)
	local client, file = context.client, context.file
	local job, cancelled
	local function run(command, options, on_exit)
		if cancelled then
			return
		end
		options = vim.tbl_extend("force", { env = offline, text = true, timeout = 20000 }, options)
		job = vim.system(command, options, vim.schedule_wrap(function(result)
			if result.code == 0 then
				on_exit(result.stdout)
			else
				done(nil, result.stderr ~= "" and result.stderr or "go doc took too long")
			end
		end))
	end
	find_symbol(client, context.locations, function(location, symbol)
		if not location then
			done(nil, "go doc has nothing on this name")
			return
		end
		local directory = vim.fs.dirname(vim.uri_to_fname(location.uri))
		run({ "go", "env", "-json", "GOMODCACHE", "GOROOT" }, { cwd = vim.fs.dirname(file) }, function(output)
			local environment = vim.json.decode(output)
			local path = import_path(directory, environment)
			-- libraries are looked up from the project, so that it decides their versions
			local is_library = import_path(vim.fs.dirname(file), environment) ~= nil
			local cwd = not path and directory or is_library and context.root or vim.fs.dirname(file)
			local command = { "go", "doc" }
			if symbol:match("^%l") or symbol:match("%.%l") or symbol:match("^_") then
				table.insert(command, "-u")
			end
			vim.list_extend(command, { path or ".", symbol ~= "" and symbol or nil })
			run(command, { cwd = cwd }, function(text)
				path = text:match('^package [^\n]*// import "([^"]+)"') or path or directory
				done({
					title = path .. (symbol ~= "" and "." .. symbol or ""),
					lines = to_markdown(text, symbol == ""),
					page = "/" .. path .. (symbol ~= "" and "#" .. symbol or ""),
					cwd = cwd,
				})
			end)
		end)
	end)
	return function()
		cancelled = true
		if job then
			job:kill("sigterm")
		end
	end
end

function M.open(context, item)
	local command = { "sh", "-c", until_stdin_closes, "sh", "go", "doc", "-http" }
	-- go doc would open the browser itself, but only for its first page
	local options = { cwd = item.cwd, detach = true, env = { BROWSER = "/usr/bin/true" } }
	pages.open("go:" .. context.root, command, options, item.page)
end

return M

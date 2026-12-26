-- TypeScript and JavaScript, from tsserver. There's no documentation tool to run, so this asks the server that's
-- already running for each piece.
local popup = require("peekdocs.popup")

local M = { client = "ts_ls" }

local longest_code, longest_member, most_members = 20, 160, 60
-- the members are listed after the code, so it needn't show them all
local longest_code_with_members = 5

local type_members = { "property", "method", "getter", "setter", "accessor", "enum member" }
local callables = { "function", "local function", "method" }
local module_members = { "const", "let", "var", "function", "class", "interface", "type", "enum", "module" }

-- Sends tsserver's own requests, since LSP's list no members for a file that isn't open. Only the semantic server,
-- target 0, knows the project's other files.
local function request(client, command, arguments, callback)
	client:request("workspace/executeCommand", {
		command = "typescript.tsserverRequest",
		arguments = { command, arguments, { executionTarget = 0 } },
	}, function(failure, result)
		callback(result and result.body, failure and vim.split(failure.message, "\n")[1])
	end)
end

local function quick_info(client, file, start, callback)
	request(client, "quickinfo", { file = file, line = start.line, offset = start.offset }, callback)
end

-- tsserver sends prose either as a string or in parts
local function prose(text)
	if type(text) == "table" then
		text = table.concat(vim.tbl_map(function(part)
			return part.text
		end, text))
	end
	return (vim.trim(text or ""):gsub("{@link%a* ([^}|]+)[^}]*}", "`%1`"))
end

local function start_of(item)
	return (item.nameSpan or item.spans[1]).start
end

-- An overloaded function is one item, which only has the position of its first name
local function is_overload_at(item, location)
	if not vim.list_contains(callables, item.kind) or #item.text ~= location.length then
		return false
	end
	return vim.iter(item.spans):any(function(span)
		return span.start.line == location.start.line + 1
	end)
end

-- The item at a location, and the item it's in
local function item_at(items, location, parent)
	for _, item in ipairs(items or {}) do
		local name = start_of(item)
		if name.line == location.start.line + 1 and name.offset == location.start.character + 1 then
			return item, parent
		end
		local found, container = item_at(item.childItems, location, item)
		if found then
			return found, container
		end
		if is_overload_at(item, location) then
			return item, parent
		end
	end
end

local function members_of(item, kinds, modifier)
	local members, seen = {}, {}
	for _, child in ipairs(item.childItems or {}) do
		local modifiers = vim.split(child.kindModifiers or "", ",")
		local is_wanted = vim.list_contains(kinds, child.kind) and not vim.list_contains(modifiers, "private")
		if is_wanted and not seen[child.text] and (not modifier or vim.list_contains(modifiers, modifier)) then
			seen[child.text] = true
			table.insert(members, child)
		end
	end
	table.sort(members, function(first, second)
		local a, b = start_of(first), start_of(second)
		return a.line < b.line or a.line == b.line and a.offset < b.offset
	end)
	return members
end

local function package_of(file)
	local name = file:match(".*/node_modules/(@[^/]+/[^/]+)/") or file:match(".*/node_modules/([^/@]+)/")
	return name, name and file:match("^(.*/node_modules/)") .. name
end

local function is_builtin(file)
	return file:match("/typescript/lib/lib%.[^/]*d%.ts$") ~= nil
end

-- Finds what each location is, and calls back with one entry for each that tsserver knows
local function read_locations(client, locations, callback)
	local entries, waiting = {}, #locations
	if waiting == 0 then
		callback(entries)
	end
	for index, location in ipairs(locations) do
		local file = vim.uri_to_fname(location.uri)
		request(client, "navtree", { file = file }, function(tree)
			local entry = { file = file, is_type = location.is_type, members = {} }
			local item, parent = item_at(tree and tree.childItems, location)
			if item and item.kind == "constructor" then
				item, parent = parent, nil
			end
			if item then
				local container = parent and vim.list_contains(type_members, item.kind) and parent.text .. "." or ""
				entry.name, entry.kind, entry.start = container .. item.text, item.kind, start_of(item)
				entry.members = members_of(item, type_members)
			elseif tree and location.start.line == 0 and location.start.character == 0 then
				entry.members = members_of(tree, module_members, "export")
				entry.is_module = true
			end
			entries[index] = entry
			waiting = waiting - 1
			if waiting == 0 then
				callback(entries)
			end
		end)
	end
end

local function is_callable(entry, info)
	return vim.list_contains(callables, entry.kind) or info ~= nil and info.displayString:match("^[^:]-: [(<].*=>") ~= nil
end

-- What tsserver lists under a variable is whatever its value contains, such as the arguments of a call, so it only
-- counts as members when the value is an object
local function has_own_members(entry, info)
	local is_variable = vim.list_contains({ "const", "let", "var" }, entry.kind)
	return #entry.members > 0 and (not is_variable or info ~= nil and info.displayString:match("^[^:]-: {") ~= nil)
end

-- The entry to describe, and the members to list. A declaration can be spread over several places, as Promise is.
local function choose(entries, info)
	local chosen = entries[1]
	if not chosen or is_callable(chosen, info) then
		return chosen, {}
	end
	local best
	for _, entry in ipairs(entries) do
		-- the type of a Foo[] is both Array and Foo, and Foo says more
		local rank = (entry.is_type and 2 or 0) + (is_builtin(entry.file) and 1 or 0)
		if has_own_members(entry, info) and (not best or rank < best.rank) then
			best = { entry = entry, rank = rank }
		end
	end
	if not best then
		return chosen, {}
	end
	local members, seen = {}, {}
	for _, entry in ipairs(entries) do
		if entry == best.entry or entry.name and entry.name == best.entry.name then
			for _, member in ipairs(entry.members) do
				if not seen[member.text] then
					seen[member.text] = true
					table.insert(members, { file = entry.file, name = member.text, start = start_of(member) })
				end
			end
		end
	end
	return best.entry, members
end

local function code_of(info, longest)
	local code = info.displayString:gsub("^%(alias%) ", ""):gsub("\nimport [^\n]*$", "")
	local lines = vim.split(code, "\n")
	if #lines > longest then
		lines = vim.list_slice(lines, 1, longest)
		table.insert(lines, "// …")
	end
	return lines
end

local function describe(info)
	local lines = {}
	local text = prose(info.documentation)
	if text ~= "" then
		vim.list_extend(lines, vim.split(text, "\n"))
	end
	for _, tag in ipairs(info.tags or {}) do
		local value = prose(tag.text)
		if tag.name == "example" and not value:find("```", 1, true) then
			value = "\n```typescript\n" .. value .. "\n```"
		end
		vim.list_extend(lines, { "", unpack(vim.split("**@" .. tag.name .. "** " .. value, "\n")) })
	end
	return lines
end

local function describe_member(name, info)
	local code = info.displayString:gsub("^%([%l ]+%) ", ""):gsub(" %(%+%d+ overloads?%)$", ""):gsub("%s+", " ")
	local _, container = code:find("." .. name, 1, true)
	if container then
		code = code:sub(container - #name + 1)
	end
	if vim.fn.strchars(code) > longest_member then
		code = vim.fn.strcharpart(code, 0, longest_member) .. "…"
	end
	local lines = { code:find("`", 1, true) and "- `` " .. code .. " ``" or "- `" .. code .. "`" }
	local summary = vim.split(prose(info.documentation), "\n%s*\n")[1]
	if summary ~= "" then
		table.insert(lines, "  " .. summary:gsub("%s+", " "))
	end
	return lines
end

local function title_of(entry, root)
	if is_builtin(entry.file) and entry.name then
		return entry.name
	end
	local place = package_of(entry.file) or vim.fs.relpath(root, entry.file) or entry.file
	return place .. (entry.name and " › " .. entry.name or "")
end

function M.look_up(context, done)
	local client, cancelled = context.client, false
	local start = { line = context.position.line + 1, offset = context.position.character + 1 }

	local function finish(info, type_info, entry, members, infos)
		local lines = {}
		if info then
			-- all that tsserver says of a module is its path, which the title has
			if not (entry and entry.is_module) then
				table.insert(lines, "```typescript")
				vim.list_extend(lines, code_of(info, #members > 0 and longest_code_with_members or longest_code))
				table.insert(lines, "```")
			end
			vim.list_extend(lines, describe(info))
		end
		if type_info and type_info.displayString ~= (info or {}).displayString then
			vim.list_extend(lines, { "", "Its type is `" .. entry.name .. "`.", "" })
			vim.list_extend(lines, describe(type_info))
		end
		local listed = {}
		for index, member in ipairs(members) do
			if infos[index] then
				vim.list_extend(listed, describe_member(member.name, infos[index]))
			end
		end
		if #listed > 0 then
			vim.list_extend(lines, { "", entry.is_module and "## Exports" or "## Members", "" })
			vim.list_extend(lines, listed)
			if members.more > 0 then
				table.insert(lines, "- … and " .. members.more .. " more")
			end
		end
		while lines[1] == "" do
			table.remove(lines, 1)
		end
		local link = table.concat(lines, "\n"):match("%[MDN Reference%]%((https://[^)]+)%)")
		done({ title = entry and title_of(entry, context.root) or context.title, lines = lines, entry = entry, link = link })
	end

	quick_info(client, context.file, start, function(info, failure)
		read_locations(client, context.locations, function(entries)
			if cancelled then
				return
			end
			local entry, members = choose(entries, info)
			if #members == 0 and (not info or entry and entry.is_module) then
				done(nil, failure or "TypeScript has nothing on this name")
				return
			end
			members.more = math.max(0, #members - most_members)
			local type_info, infos = nil, {}
			local wanted = vim.list_slice(members, 1, most_members)
			wanted.more = members.more
			local waiting = #wanted + 1
			local function arrived()
				waiting = waiting - 1
				if waiting == 0 and not cancelled then
					finish(info, type_info, entry, wanted, infos)
				end
			end
			for index, member in ipairs(wanted) do
				quick_info(client, member.file, member.start, function(result)
					infos[index] = result
					arrived()
				end)
			end
			if entry and entry.is_type and entry.start then
				quick_info(client, entry.file, entry.start, function(result)
					type_info = result
					arrived()
				end)
			else
				arrived()
			end
		end)
	end)
	return function()
		cancelled = true
	end
end

-- There's no local server to start, so this opens the page on the web that the name's package points to
function M.open(_, item)
	local file = item.entry and item.entry.file or ""
	if item.link then
		vim.ui.open(item.link)
	elseif is_builtin(file) and item.entry.name then
		local name = item.entry.name:gsub("Constructor%f[%W]", ""):gsub("%.", "/")
		vim.ui.open("https://developer.mozilla.org/docs/Web/JavaScript/Reference/Global_Objects/" .. name)
	else
		local package, directory = package_of(file)
		if not package then
			popup.warn("this project's own code has no page to open")
			return
		end
		local manifest = vim.fs.joinpath(directory, "package.json")
		local homepage = vim.fn.filereadable(manifest) == 1 and vim.json.decode(table.concat(vim.fn.readfile(manifest), "\n")).homepage
		local is_web = type(homepage) == "string" and homepage:match("^https?://")
		vim.ui.open(is_web and homepage or "https://www.npmjs.com/package/" .. package)
	end
end

return M

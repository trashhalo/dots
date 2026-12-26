-- Terraform and OpenTofu. terraform-ls knows which provider and version a block uses, and OpenTofu's registry has that
-- version's documentation as Markdown.
local popup = require("peekdocs.popup")

local M = { client = "terraformls" }

local cache = vim.fs.joinpath(vim.fn.stdpath("cache"), "peekdocs", "terraform")

local registry = "https://api.opentofu.org/registry/docs/providers/"

-- Where the two registries keep the page for each type of block
local pages = {
	resource = { markdown = "resources/%s.md", web = "/resources/%s" },
	data = { markdown = "datasources/%s.md", web = "/data-sources/%s" },
	ephemeral = { markdown = "ephemeral/%s.md", web = "/ephemeral-resources/%s" },
	provider = { markdown = "index.md", web = "" },
}

local releases = {}

-- Parses text and returns its outermost body, which holds the blocks
local function body_of(text)
	local tree = vim.treesitter.get_string_parser(text, "terraform"):parse()[1]
	for node in tree:root():iter_children() do
		if node:type() == "body" then
			return node
		end
	end
end

local function read(path)
	local buffer = vim.fn.bufnr(path)
	local is_loaded = buffer ~= -1 and vim.api.nvim_buf_is_loaded(buffer)
	return table.concat(is_loaded and vim.api.nvim_buf_get_lines(buffer, 0, -1, false) or vim.fn.readfile(path), "\n")
end

local function terraform_files(directory)
	return vim.fn.glob(vim.fs.joinpath(vim.fn.escape(directory, "[]*?"), "*.tf"), true, true)
end

local function child_at(body, row)
	for node in body:iter_children() do
		local first, _, last = node:range()
		if node:type() ~= "comment" and row >= first and row <= last then
			return node
		end
	end
end

-- A block's type, its labels, the row it starts on, and its body
local function read_block(node, text)
	if not node or node:type() ~= "block" then
		return nil
	end
	local block = { labels = {}, row = (node:range()) }
	for child in node:iter_children() do
		local kind = child:type()
		if kind == "identifier" and not block.type then
			block.type = vim.treesitter.get_node_text(child, text)
		elseif kind == "string_lit" or kind == "identifier" then
			local _, column = child:range()
			block.label_column = block.label_column or column + 1
			table.insert(block.labels, (vim.treesitter.get_node_text(child, text):gsub('"', "")))
		elseif kind == "body" then
			block.body = child
		end
	end
	return block
end

local function attributes_of(block, text)
	local attributes = {}
	for node in (block.body and block.body:iter_children() or function() end) do
		if node:type() == "attribute" then
			local name, value = node:named_child(0), node:named_child(1)
			attributes[vim.treesitter.get_node_text(name, text)] = { text = vim.treesitter.get_node_text(value, text), row = (node:range()) }
		end
	end
	return attributes
end

local function unquote(value)
	return value and value.text:match('^"(.*)"$')
end

-- The text of a heredoc or a quoted string on one line
local function sentence(value)
	local text = unquote(value) or value and value.text:match("^<<%-?%w+\n(.*)\n%s*%w+$") or ""
	return (vim.trim(text):gsub("\\n", " "):gsub('\\"', '"'):gsub("%s+", " "))
end

local function inline(code)
	code = code:gsub("%s+", " ")
	return code:find("`", 1, true) and "`` " .. code .. " ``" or "`" .. code .. "`"
end

-- The block or local at a definition, under the comment written above it
local function describe_definition(location)
	local path = vim.uri_to_fname(location.uri)
	local text = read(path)
	local node = child_at(body_of(text), location.start.line)
	local block = read_block(node, text)
	if block and block.type == "locals" then
		node = child_at(block.body, location.start.line)
	end
	if not node then
		return nil
	end
	local rows = vim.split(text, "\n")
	local first, _, last = node:range()
	local comment = {}
	for row = first, 1, -1 do
		local line = rows[row]:match("^%s*#+ ?(.*)$") or rows[row]:match("^%s*// ?(.*)$")
		if not line then
			break
		end
		table.insert(comment, 1, line)
	end
	local lines = { "```terraform" }
	local code = vim.text.indent(0, table.concat(vim.list_slice(rows, first + 1, last + 1), "\n"))
	vim.list_extend(lines, vim.split(code, "\n"))
	table.insert(lines, "```")
	return vim.list_extend(lines, comment), path
end

-- Finds a block by its type and labels in the first folder that has it
local function find_block(folders, kind, labels)
	for _, folder in ipairs(folders) do
		for _, path in ipairs(terraform_files(folder)) do
			for row, line in ipairs(vim.split(read(path), "\n")) do
				if line:match("^(%l+)") == kind and vim.deep_equal(vim.iter(line:gmatch('"([^"]+)"')):totable(), labels) then
					return { uri = vim.uri_from_fname(path), start = { line = row - 1, character = 0 } }
				end
			end
		end
	end
end

-- Finds what terraform-ls can't: the variable that a .tfvars file sets, when the file is in a folder of its own such as
-- environments/dev, and references to resources whose provider it doesn't know
local function find_declaration(context, line)
	local directory = vim.fs.dirname(context.file)
	if context.file:match("%.tfvars$") then
		local folders = { directory }
		for parent in vim.fs.parents(directory) do
			if not vim.fs.relpath(context.root, parent) then
				break
			end
			table.insert(folders, parent)
		end
		return find_block(folders, "variable", { context.title })
	end
	local column = context.position.character + 1
	for first, reference, last in line:gmatch("()([%a_][%w_.-]*)()") do
		if column >= first and column < last then
			local parts = vim.split(reference, ".", { plain = true })
			if parts[1] == "data" and #parts > 2 then
				return find_block({ directory }, "data", { parts[2], parts[3] })
			elseif parts[1] == "module" and #parts > 1 then
				return find_block({ directory }, "module", { parts[2] })
			elseif #parts > 1 then
				return find_block({ directory }, "resource", { parts[1], parts[2] })
			end
		end
	end
end

-- The folder a module block uses. init records where it put the ones it downloaded.
local function module_directory(source, name, directory)
	if source:match("^%.%.?/") then
		return vim.fs.normalize(vim.fs.joinpath(directory, source))
	end
	local manifest = vim.fs.joinpath(directory, ".terraform", "modules", "modules.json")
	if vim.fn.filereadable(manifest) == 1 then
		for _, module in ipairs(vim.json.decode(read(manifest)).Modules or {}) do
			if module.Key == name then
				return vim.fs.joinpath(directory, module.Dir)
			end
		end
	end
end

local function describe_module(directory)
	local inputs, outputs = {}, {}
	for _, path in ipairs(terraform_files(directory)) do
		local text = read(path)
		local body = body_of(text)
		for node in (body and body:iter_children() or function() end) do
			local block = read_block(node, text)
			if block and (block.type == "variable" or block.type == "output") then
				local attributes = attributes_of(block, text)
				local line = "- `" .. block.labels[1] .. "`"
				if block.type == "variable" then
					line = "- " .. inline(block.labels[1] .. ": " .. (attributes.type and attributes.type.text or "any"))
					line = line .. (attributes.default and " = " .. inline(attributes.default.text) or " *required*")
				end
				local list = block.type == "variable" and inputs or outputs
				table.insert(list, line)
				local description = sentence(attributes.description)
				if description ~= "" then
					table.insert(list, "  " .. description)
				end
			end
		end
	end
	local lines = {}
	for _, section in ipairs({ { "## Inputs", inputs }, { "## Outputs", outputs } }) do
		if #section[2] > 0 then
			vim.list_extend(lines, { section[1], "" })
			vim.list_extend(lines, section[2])
			table.insert(lines, "")
		end
	end
	return lines
end

-- A registry page without its front matter and the HTML that only a browser can show
local function clean_page(text)
	text = text:gsub("\r", ""):gsub("^%-%-%-\n.-\n%-%-%-\n", ""):gsub("<!%-%-.-%-%->", ""):gsub("<div.-</div>", ""):gsub("<a [^>]*></a>", "")
	return vim.split((vim.trim(text):gsub("\n\n\n+", "\n\n")), "\n")
end

local function download(path, callback)
	local command = { "curl", "--fail", "--silent", "--show-error", "--location", "--max-time", "10", registry .. path }
	vim.system(command, { text = true }, vim.schedule_wrap(function(result)
		callback(result.code == 0 and result.stdout or nil)
	end))
end

local function fetch_page(path, callback)
	local file = vim.fs.joinpath(cache, path)
	if vim.fn.filereadable(file) == 1 then
		callback(clean_page(read(file)))
		return
	end
	download(path, function(text)
		if not text then
			callback()
			return
		end
		-- a version's documentation never changes, so it's only fetched once
		vim.fn.mkdir(vim.fs.dirname(file), "p")
		vim.fn.writefile(vim.split(text, "\n"), file)
		callback(clean_page(text))
	end)
end

-- The providers a folder asks for, by the name it gives them, each with an address and a version constraint
local function required_providers(directory)
	local providers = {}
	for _, path in ipairs(terraform_files(directory)) do
		local text = read(path)
		local body = text:find("required_providers", 1, true) and body_of(text)
		for node in (body and body:iter_children() or function() end) do
			local terraform = read_block(node, text)
			for child in (terraform and terraform.type == "terraform" and terraform.body and terraform.body:iter_children() or function() end) do
				local block = read_block(child, text)
				for name, value in pairs(block and block.type == "required_providers" and attributes_of(block, text) or {}) do
					local settings = value.text:gsub("#[^\n]*", "")
					local source = settings:match('source%s*=%s*"([^"]+)"')
					providers[name] = {
						address = source and source:lower():match("([%w_-]+/[%w_-]+)$"),
						constraint = settings:match('version%s*=%s*"([^"]+)"'),
					}
				end
			end
		end
	end
	return providers
end

-- The versions that init chose, by address
local function locked_versions(directory)
	local versions, path = {}, vim.fs.joinpath(directory, ".terraform.lock.hcl")
	if vim.fn.filereadable(path) == 1 then
		for address, version in read(path):gmatch('provider "[^"/]+/([^"]+)" {%s*version%s*=%s*"([^"]+)"') do
			versions[address:lower()] = version
		end
	end
	return versions
end

local function satisfies(version, constraint)
	for part in vim.gsplit(constraint, ",") do
		local operator, wanted = part:match("^%s*([=!<>~]*)%s*v?([%w.+-]+)%s*$")
		local target = wanted and vim.version.parse(wanted)
		if not target then
			return false
		end
		local order = vim.version.cmp(version, target)
		local is_match
		if operator == "~>" then
			-- only the last number given may grow
			local numbers = vim.split(wanted:match("^[%d.]+"), ".", { plain = true })
			is_match = order >= 0 and (#numbers < 2 or version.major == target.major) and (#numbers < 3 or version.minor == target.minor)
		else
			is_match = ({ [""] = order == 0, ["="] = order == 0, ["!="] = order ~= 0, [">"] = order > 0, [">="] = order >= 0, ["<"] = order < 0, ["<="] = order <= 0 })[operator]
		end
		if not is_match then
			return false
		end
	end
	return true
end

-- Calls back with the newest release of a provider that a constraint allows
local function newest_release(address, constraint, callback)
	local function choose()
		local best
		for _, release in ipairs(releases[address]) do
			local version = vim.version.parse(release.id)
			if version and not version.prerelease and satisfies(version, constraint) and (not best or vim.version.gt(version, best)) then
				best = version
			end
		end
		callback(best and tostring(best))
	end
	if releases[address] then
		choose()
		return
	end
	download(address .. "/index.json", function(text)
		if not text then
			callback()
			return
		end
		releases[address] = vim.json.decode(text).versions
		choose()
	end)
end

-- Calls back with the registry page for a block, in the version the project uses, or nil if it can't have one. The hover
-- over the block's type names the version terraform-ls knows, which is the newest when the project hasn't run init.
local function find_page(block, hover, directory, callback)
	local kind = block and pages[block.type]
	local name = kind and block.labels[1]
	if not name then
		callback()
		return
	end
	local address, known = hover:match("^`[^`]+` ([%w_-]+/[%w_-]+) ([%w.+-]+)\n")
	local provider = block.type == "provider" and name or name:match("^[^_]+")
	local required = required_providers(directory)[provider] or {}
	address = required.address or address or "hashicorp/" .. provider
	local function found(version)
		if not version then
			callback({ name = name, address = address })
			return
		end
		local slug = name:gsub("^[^_]+_", "")
		callback({
			name = name,
			address = address,
			version = version,
			known = known,
			path = ("%s/v%s/"):format(address, version) .. kind.markdown:format(slug),
			link = ("https://registry.terraform.io/providers/%s/%s/docs"):format(address, version) .. kind.web:format(slug),
		})
	end
	local locked = locked_versions(directory)[address]
	if locked or not required.constraint and known then
		found(locked or known)
	else
		newest_release(address, required.constraint or ">= 0", found)
	end
end

-- The list items about an argument on a registry page
local function find_argument(lines, name)
	local found, is_inside = {}, false
	for _, line in ipairs(lines) do
		if line:match("^%s*[-*] ") then
			is_inside = line:match("^%s*[-*] `([^`]+)`") == name
		elseif line == "" or line:match("^#") then
			is_inside = false
		end
		if is_inside then
			table.insert(found, line)
		end
	end
	return found
end

function M.look_up(context, on_done)
	local client, cancelled = context.client, false
	local uri, directory = vim.uri_from_fname(context.file), vim.fs.dirname(context.file)
	local text = read(context.file)
	local row = context.position.line
	local body = body_of(text)
	local block = body and read_block(child_at(body, row), text)
	local header = block and block.label_column and { line = block.row, character = block.label_column }

	local function done(...)
		if not cancelled then
			on_done(...)
		end
	end

	local function hover_at(position, callback)
		client:request("textDocument/hover", { textDocument = { uri = uri }, position = position }, function(_, result)
			callback(result and result.contents.value or "")
		end)
	end

	local function show_page(hover)
		find_page(block, hover, directory, function(page)
			if not page then
				done({ title = context.title, lines = vim.split(hover, "\n") })
				return
			end
			local function show(lines)
				if not lines then
					lines = vim.list_extend(vim.split(hover, "\n"), { "", "*Its page couldn't be loaded from the registry.*" })
				end
				done({ title = page.name .. " · " .. page.address .. " " .. (page.version or ""), lines = lines, link = page.link })
			end
			if page.path then
				fetch_page(page.path, show)
			else
				show()
			end
		end)
	end

	-- An argument's own description, or what its block's page says when terraform-ls doesn't know the provider
	local function show_argument(hover)
		hover_at(header, function(header_hover)
			find_page(block, header_hover, directory, function(page)
				if not page then
					done(hover ~= "" and { title = context.title, lines = vim.split(hover, "\n") } or nil, "terraform-ls has nothing on this name")
					return
				end
				local item = { title = page.name .. " › " .. context.title, lines = vim.split(hover, "\n"), link = page.link }
				if hover ~= "" then
					if page.version and page.known and page.version ~= page.known then
						vim.list_extend(item.lines, { "", ("*This describes %s, but the project uses %s.*"):format(page.known, page.version) })
					end
					done(item)
					return
				end
				if not page.path then
					done(nil, "the registry couldn't be reached")
					return
				end
				fetch_page(page.path, function(lines)
					item.lines = find_argument(lines or {}, context.title)
					done(#item.lines > 0 and item or nil, lines and "its page doesn't mention this name" or "its page couldn't be loaded from the registry")
				end)
			end)
		end)
	end

	local function show_module(source)
		local address = unquote(source) or ""
		local folder = module_directory(address, block.labels[1], directory)
		local lines = folder and describe_module(folder) or {}
		if #lines == 0 then
			lines = { folder and "This module has no inputs or outputs." or "Run `init` to download this module, so that its inputs and outputs can be read." }
		end
		local published = address:match("^[%w_-]+/[%w_-]+/[%w_-]+$")
		done({
			title = "module " .. address,
			lines = lines,
			link = published and "https://registry.terraform.io/modules/" .. published .. "/latest",
		})
	end

	local source = block and block.type == "module" and attributes_of(block, text).source
	if source and (row == block.row or row == source.row) then
		show_module(source)
	elseif header and row == block.row and pages[block.type] then
		-- every word in a header is about the block's type
		hover_at(header, show_page)
	else
		hover_at(context.position, function(hover)
			local locations = context.locations
			if #locations == 0 then
				locations = { find_declaration(context, vim.split(text, "\n")[row + 1]) }
			end
			for _, location in ipairs(locations) do
				local lines, path = describe_definition(location)
				if lines then
					local name = hover:match("^`([^`]+)`") or context.title
					done({ title = name .. " · " .. (vim.fs.relpath(directory, path) or vim.fs.basename(path)), lines = lines })
					return
				end
			end
			if header and row ~= block.row then
				show_argument(hover)
			elseif hover ~= "" then
				done({ title = context.title, lines = vim.split(hover, "\n") })
			else
				done(nil, "terraform-ls has nothing on this name")
			end
		end)
	end
	return function()
		cancelled = true
	end
end

function M.open(_, item)
	if item.link then
		vim.ui.open(item.link)
	else
		popup.warn("this project's own code has no page to open")
	end
end

return M

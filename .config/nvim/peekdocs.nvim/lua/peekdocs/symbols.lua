local M = {}

-- The symbol whose name starts at a position, after the symbols it's inside, outermost first
function M.path_to(symbols, start)
	for _, symbol in ipairs(symbols or {}) do
		local name = symbol.selectionRange.start
		if name.line == start.line and name.character == start.character then
			return { symbol }
		end
		local path = M.path_to(symbol.children, start)
		if path then
			table.insert(path, 1, symbol)
			return path
		end
	end
end

return M

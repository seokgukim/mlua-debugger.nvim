-- mlua-debugger UI module
-- Provides panels for stack trace, variables, and console output

local M = {}

local api = vim.api
local adapter = require("mlua-debugger.adapter")

---@class MluaDebuggerUIConfig
---@field width number Width of side panel (default: 50)
---@field height number Height of bottom panel (default: 8)
---@field position string Position of panels: "left", "right" (default: "right")
local default_config = {
	width = 50,
	height = 8,
	position = "right",
}

---@type MluaDebuggerUIConfig
M.config = vim.deepcopy(default_config)

-- UI state
local state = {
	panels = {
		stack = { win = nil, buf = nil },
		variables = { win = nil, buf = nil },
		watches = { win = nil, buf = nil },
		environment = { win = nil, buf = nil },
		console = { win = nil, buf = nil },
	},
	stopped_line = {
		bufnr = nil,
		line = nil,
		ns_id = nil,
		extmark_id = nil,
	},
	console_lines = {},
	current_exec_space = nil,
	current_stack_frame_id = nil,
	watches = {},
	-- Variables state
	scopes = nil,
	expanded_references = {}, -- Set of variablesReference -> boolean
	variables_map = {}, -- Map of line number -> variable object
}

-- Highlight groups
local highlights = {
	stopped_line = "MluaDebuggerStoppedLine",
	stack_frame = "MluaDebuggerStackFrame",
	stack_current = "MluaDebuggerStackCurrent",
	variable_name = "MluaDebuggerVariableName",
	variable_type = "MluaDebuggerVariableType",
	variable_value = "MluaDebuggerVariableValue",
	console_info = "MluaDebuggerConsoleInfo",
	console_error = "MluaDebuggerConsoleError",
	panel_title = "MluaDebuggerPanelTitle",
	button_normal = "MluaDebuggerButton",
	button_hover = "MluaDebuggerButtonHover",
}

-- Forward declarations
local render_variables
local render_stack_trace
local render_watches
local render_environment
local render_console
local refresh_watches

local function clear_watch_results()
	for _, watch in ipairs(state.watches) do
		watch.value = nil
		watch.type = nil
		watch.error = nil
		watch.variablesReference = nil
	end
end

---Setup highlight groups
local function setup_highlights()
	-- Stopped line - background highlight
	api.nvim_set_hl(0, highlights.stopped_line, { bg = "#3a3a00", default = true })
	-- Stack frames
	api.nvim_set_hl(0, highlights.stack_frame, { fg = "#8888ff", default = true })
	api.nvim_set_hl(0, highlights.stack_current, { fg = "#ffff00", bold = true, default = true })
	-- Variables
	api.nvim_set_hl(0, highlights.variable_name, { fg = "#9cdcfe", default = true })
	api.nvim_set_hl(0, highlights.variable_type, { fg = "#4ec9b0", italic = true, default = true })
	api.nvim_set_hl(0, highlights.variable_value, { fg = "#ce9178", default = true })
	-- Console
	api.nvim_set_hl(0, highlights.console_info, { fg = "#aaaaaa", default = true })
	api.nvim_set_hl(0, highlights.console_error, { fg = "#ff8888", default = true })
	-- Panel title
	api.nvim_set_hl(0, highlights.panel_title, { fg = "#ffffff", bold = true, default = true })
	-- Buttons
	api.nvim_set_hl(0, highlights.button_normal, { fg = "#88ff88", bg = "#333333", bold = true, default = true })
	api.nvim_set_hl(0, highlights.button_hover, { fg = "#ffffff", bg = "#555555", bold = true, default = true })

	-- Create namespace for stopped line
	state.stopped_line.ns_id = api.nvim_create_namespace("mlua_debugger_stopped")
end

---Toggle variable expansion
---@param buf number
local function toggle_variable_expand(buf)
	local cursor = api.nvim_win_get_cursor(0)
	local row = cursor[1]
	local var = state.variables_map[row]

	if var and var.variablesReference > 0 then
		local is_expanded = state.expanded_references[var.variablesReference]

		if is_expanded then
			-- Collapse
			state.expanded_references[var.variablesReference] = false
			render_variables()
		else
			-- Expand
			state.expanded_references[var.variablesReference] = true
			
			-- Check if we already have children
			if var.children then
				render_variables()
			else
				-- Fetch children
				adapter.getVariables(var.variablesReference, function(result)
					if result and result.variables then
						var.children = result.variables
						vim.schedule(function()
							render_variables()
						end)
					end
				end)
			end
		end
	end
end

---Setup keymaps for variables panel
---@param buf number
local function setup_variables_keymaps(buf)
	local opts = { buffer = buf, silent = true, nowait = true }
	
	-- Toggle expansion on click or Enter
	vim.keymap.set("n", "<CR>", function() toggle_variable_expand(buf) end, opts)
	vim.keymap.set("n", "<2-LeftMouse>", function() toggle_variable_expand(buf) end, opts)
	vim.keymap.set("n", "o", function() toggle_variable_expand(buf) end, opts)
	
	-- Standard debug keys
	vim.keymap.set("n", "<F5>", function() adapter.continue() end, opts)
	vim.keymap.set("n", "<F10>", function() adapter.next() end, opts)
	vim.keymap.set("n", "<F11>", function() adapter.stepIn() end, opts)
	vim.keymap.set("n", "<S-F11>", function() adapter.stepOut() end, opts)
end

---Setup debug keymaps for other panels
---@param buf number
local function setup_debug_keymaps(buf)
	local opts = { buffer = buf, silent = true, nowait = true }
	
	-- Standard debug keys
	vim.keymap.set("n", "<F5>", function() adapter.continue() end, opts)
	vim.keymap.set("n", "<F10>", function() adapter.next() end, opts)
	vim.keymap.set("n", "<F11>", function() adapter.stepIn() end, opts)
	vim.keymap.set("n", "<S-F11>", function() adapter.stepOut() end, opts)
end

---Apply common window options to a debugger panel
---@param win number
---@param opts table|nil
local function configure_panel_window(win, opts)
	opts = opts or {}
	api.nvim_win_set_option(win, "number", false)
	api.nvim_win_set_option(win, "relativenumber", false)
	api.nvim_win_set_option(win, "signcolumn", "no")
	api.nvim_win_set_option(win, "wrap", false)
	api.nvim_win_set_option(win, "cursorline", true)
	if opts.winfixwidth then
		api.nvim_win_set_option(win, "winfixwidth", true)
	end
	if opts.winfixheight then
		api.nvim_win_set_option(win, "winfixheight", true)
	end
end

---Create a buffer for a panel
---@param name string
---@return number
local function create_panel_buffer(name)
	local buf = api.nvim_create_buf(false, true)
	api.nvim_buf_set_name(buf, "mlua-debugger://" .. name)
	api.nvim_buf_set_option(buf, "buftype", "nofile")
	api.nvim_buf_set_option(buf, "bufhidden", "hide")
	api.nvim_buf_set_option(buf, "swapfile", false)
	api.nvim_buf_set_option(buf, "modifiable", false)
	api.nvim_buf_set_option(buf, "filetype", "mlua-debugger-" .. name)
	
	-- Setup specific keymaps
	if name == "variables" then
		setup_variables_keymaps(buf)
	else
		-- Setup debug keymaps for other panel buffers
		setup_debug_keymaps(buf)
	end
	
	return buf
end

---Set buffer lines
---@param buf number
---@param lines string[]
local function set_buffer_lines(buf, lines)
	api.nvim_buf_set_option(buf, "modifiable", true)
	api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	api.nvim_buf_set_option(buf, "modifiable", false)
end

---Open a panel window
---@param panel_name string
---@param split_cmd string
---@return number win_id
local function open_panel_window(panel_name, split_cmd)
	local panel = state.panels[panel_name]

	-- Create buffer if needed
	if not panel.buf or not api.nvim_buf_is_valid(panel.buf) then
		panel.buf = create_panel_buffer(panel_name)
	end

	-- Check if window already exists
	if panel.win and api.nvim_win_is_valid(panel.win) then
		return panel.win
	end

	-- Create window
	vim.cmd(split_cmd)
	panel.win = api.nvim_get_current_win()
	api.nvim_win_set_buf(panel.win, panel.buf)

	-- Set window options
	configure_panel_window(panel.win, { winfixwidth = true, winfixheight = true })

	return panel.win
end

---Render watches panel
render_watches = function()
	local panel = state.panels.watches
	if not panel.buf or not api.nvim_buf_is_valid(panel.buf) then
		return
	end

	local lines = { "╭─ Watches ─╮", "" }
	if #state.watches == 0 then
		table.insert(lines, "  (no watches)")
		table.insert(lines, "  :MluaDebug watchadd <expr>")
	else
		for i, watch in ipairs(state.watches) do
			local value = watch.value or "(not evaluated)"
			if watch.error then
				value = "Error: " .. watch.error
			end
			local type_str = watch.type and watch.type ~= "" and string.format(" : %s", watch.type) or ""
			table.insert(lines, string.format("  %d. %s%s = %s", i, watch.expression, type_str, value))
		end
	end
	table.insert(lines, "")
	table.insert(lines, "╰───────────╯")

	set_buffer_lines(panel.buf, lines)
	api.nvim_buf_clear_namespace(panel.buf, state.stopped_line.ns_id, 0, -1)
	api.nvim_buf_add_highlight(panel.buf, state.stopped_line.ns_id, highlights.panel_title, 0, 0, -1)
end

---Render environment panel
render_environment = function()
	local panel = state.panels.environment
	if not panel.buf or not api.nvim_buf_is_valid(panel.buf) then
		return
	end

	local exec_space = state.current_exec_space
	if not exec_space or exec_space == "" then
		exec_space = "(not set)"
	end

	local lines = {
		"╭─ Environment ─╮",
		string.format("  ExecSpace = %s", exec_space),
		"╰───────────────╯",
	}

	set_buffer_lines(panel.buf, lines)
	api.nvim_buf_clear_namespace(panel.buf, state.stopped_line.ns_id, 0, -1)
	api.nvim_buf_add_highlight(panel.buf, state.stopped_line.ns_id, highlights.panel_title, 0, 0, -1)
end

---Close a panel window
---@param panel_name string
local function close_panel_window(panel_name)
	local panel = state.panels[panel_name]
	if panel.win and api.nvim_win_is_valid(panel.win) then
		api.nvim_win_close(panel.win, true)
	end
	panel.win = nil
end

---Render stack trace panel
render_stack_trace = function()
	local panel = state.panels.stack
	if not panel.buf or not api.nvim_buf_is_valid(panel.buf) then
		return
	end

	local trace = adapter.getStackTrace()
	local title = "╭─ Stack Trace ─╮"
	if trace.execSpace and trace.execSpace ~= "" then
		title = string.format("╭─ Stack Trace (%s) ─╮", trace.execSpace)
	end
	local lines = { title, "" }

	if trace.totalFrames == 0 then
		table.insert(lines, "  (no stack trace)")
	else
		for i, frame in ipairs(trace.stackFrames) do
			local prefix = i == 1 and "→ " or "  "
			local location = string.format("%s:%d", frame.source.name or "?", frame.line)
			local name = frame.name or "(anonymous)"
			table.insert(lines, string.format("%s%d. %s", prefix, i, name))
			table.insert(lines, string.format("     %s", location))
		end
	end

	table.insert(lines, "")
	table.insert(lines, "╰───────────────╯")

	set_buffer_lines(panel.buf, lines)

	-- Apply highlights
	api.nvim_buf_clear_namespace(panel.buf, state.stopped_line.ns_id, 0, -1)
	api.nvim_buf_add_highlight(panel.buf, state.stopped_line.ns_id, highlights.panel_title, 0, 0, -1)
	for i = 2, #lines - 2 do
		local line = lines[i]
		if line:match("^→") then
			api.nvim_buf_add_highlight(panel.buf, state.stopped_line.ns_id, highlights.stack_current, i - 1, 0, -1)
		elseif line:match("^%s+%d") then
			api.nvim_buf_add_highlight(panel.buf, state.stopped_line.ns_id, highlights.stack_frame, i - 1, 0, -1)
		end
	end
end

---Render a single variable recursively
---@param lines string[]
---@param var table
---@param depth number
local function render_variable_recursive(lines, var, depth)
	local indent = string.rep("  ", depth)
	local icon = "  "
	
	if var.variablesReference > 0 then
		if state.expanded_references[var.variablesReference] then
			icon = "▼ "
		else
			icon = "▶ "
		end
	end
	
	local type_str = var.type and string.format(" : %s", var.type) or ""
	local value = var.value or "nil"
	
	-- Better formatting for tables/objects
	if var.variablesReference > 0 and value:match("^table: 0x") then
		-- If it's a table and we have children, maybe show count or just "..."
		-- For now, keep the value but maybe clean it up if needed
	end
	
	if #value > 50 then
		value = value:sub(1, 47) .. "..."
	end
	
	local text = string.format("%s%s%s%s = %s", indent, icon, var.name, type_str, value)
	table.insert(lines, text)
	state.variables_map[#lines] = var
	
	-- Render children if expanded
	if var.variablesReference > 0 and state.expanded_references[var.variablesReference] and var.children then
		for _, child in ipairs(var.children) do
			render_variable_recursive(lines, child, depth + 1)
		end
	end
end

---Render variables panel
render_variables = function()
	local panel = state.panels.variables
	if not panel.buf or not api.nvim_buf_is_valid(panel.buf) then
		return
	end

	-- Reset map
	state.variables_map = {}
	local lines = { "╭─ Variables ─╮", "" }

	local scopes = state.scopes
	if not scopes or #scopes == 0 then
		table.insert(lines, "  (no variables)")
	else
		for _, scope in ipairs(scopes) do
			table.insert(lines, "┌ " .. scope.name)
			if scope.variables then
				for _, var in ipairs(scope.variables) do
					render_variable_recursive(lines, var, 1)
				end
			end
			table.insert(lines, "")
		end
	end

	table.insert(lines, "╰─────────────╯")

	set_buffer_lines(panel.buf, lines)

	-- Apply highlights
	api.nvim_buf_clear_namespace(panel.buf, state.stopped_line.ns_id, 0, -1)
	api.nvim_buf_add_highlight(panel.buf, state.stopped_line.ns_id, highlights.panel_title, 0, 0, -1)
	
	-- Highlight variables
	for i, line in ipairs(lines) do
		if state.variables_map[i] then
			-- Find positions for highlighting (handle multi-byte UTF-8 characters)
			-- Pattern: "  ▼ name : type = value" or "  ▶ name : type = value"
			local eq_pos = line:find(" = ")
			if eq_pos then
				-- Find the start of the variable name (after icon)
				-- Icons ▶ and ▼ are 3 bytes each, so skip indentation and icon
				local name_start = line:find("[%w_]")
				if name_start then
					-- Name ends at " : " or " = "
					local type_pos = line:find(" : ")
					local name_end = type_pos or eq_pos
					api.nvim_buf_add_highlight(panel.buf, state.stopped_line.ns_id, highlights.variable_name, i - 1, name_start - 1, name_end - 1)
					
					-- Type (between " : " and " = ")
					if type_pos and type_pos < eq_pos then
						api.nvim_buf_add_highlight(panel.buf, state.stopped_line.ns_id, highlights.variable_type, i - 1, type_pos + 2, eq_pos - 1)
					end
					
					-- Value (after " = ")
					api.nvim_buf_add_highlight(panel.buf, state.stopped_line.ns_id, highlights.variable_value, i - 1, eq_pos + 2, -1)
				end
			end
		end
	end
end

---Setup keymaps for console panel buttons
---@param buf number
-- Global click handlers for winbar buttons (must be global for %@ to work)
_G.MluaDebugContinue = function()
	adapter.continue()
end
_G.MluaDebugStepOver = function()
	adapter.next()
end
_G.MluaDebugStepInto = function()
	adapter.stepIn()
end
_G.MluaDebugStepOut = function()
	adapter.stepOut()
end
_G.MluaDebugStop = function()
	adapter.disconnect()
end
_G.MluaDebugClearConsole = function()
	M.clear_console()
end

local function setup_console_keymaps(buf)
	local opts = { buffer = buf, silent = true, nowait = true }

	-- Number keys for quick access (works when focused on console buffer)
	vim.keymap.set("n", "1", function()
		adapter.continue()
	end, vim.tbl_extend("force", opts, { desc = "Continue" }))
	vim.keymap.set("n", "2", function()
		adapter.next()
	end, vim.tbl_extend("force", opts, { desc = "Step Over" }))
	vim.keymap.set("n", "3", function()
		adapter.stepIn()
	end, vim.tbl_extend("force", opts, { desc = "Step Into" }))
	vim.keymap.set("n", "4", function()
		adapter.stepOut()
	end, vim.tbl_extend("force", opts, { desc = "Step Out" }))
	vim.keymap.set("n", "5", function()
		adapter.disconnect()
	end, vim.tbl_extend("force", opts, { desc = "Stop" }))
	vim.keymap.set("n", "c", function()
		M.clear_console()
	end, vim.tbl_extend("force", opts, { desc = "Clear" }))
end

-- Clickable winbar string for console panel
local console_winbar = table.concat({
	"%@v:lua.MluaDebugContinue@",
	" [▶ Continue] ",
	"%X",
	"%@v:lua.MluaDebugStepOver@",
	"[≫ Step] ",
	"%X",
	"%@v:lua.MluaDebugStepInto@",
	"[↓ Into] ",
	"%X",
	"%@v:lua.MluaDebugStepOut@",
	"[↑ Out] ",
	"%X",
	"%@v:lua.MluaDebugStop@",
	"[■ Stop] ",
	"%X",
	"%@v:lua.MluaDebugClearConsole@",
	"[∅ Clear]",
	"%X",
}, "")

---Refresh watch expressions against the current stack frame
---@param frame_id number|nil
refresh_watches = function(frame_id)
	frame_id = frame_id or state.current_stack_frame_id
	if #state.watches == 0 then
		render_watches()
		return
	end

	if not frame_id or frame_id < 0 then
		render_watches()
		return
	end

	for _, watch in ipairs(state.watches) do
		watch.value = nil
		watch.type = nil
		watch.error = nil
		adapter.evaluate(watch.expression, frame_id, "watch", function(result)
			vim.schedule(function()
				if result and result.result and not result.result:match("^Error:") then
					watch.value = result.result
					watch.type = result.type
					watch.variablesReference = result.variablesReference
				else
					watch.error = result and result.result or "unknown"
				end
				render_watches()
			end)
		end)
	end

	render_watches()
end

---Render console panel with clickable buttons
render_console = function()
	local panel = state.panels.console
	if not panel.buf or not api.nvim_buf_is_valid(panel.buf) then
		return
	end

	-- Console output lines (buttons are in winbar now)
	local lines = { "─── Console Output ───" }
	for _, entry in ipairs(state.console_lines) do
		table.insert(lines, entry.text)
	end

	if #state.console_lines == 0 then
		table.insert(lines, "(no output)")
	end

	set_buffer_lines(panel.buf, lines)

	-- Apply highlights
	api.nvim_buf_clear_namespace(panel.buf, state.stopped_line.ns_id, 0, -1)
	-- Highlight title
	api.nvim_buf_add_highlight(panel.buf, state.stopped_line.ns_id, highlights.panel_title, 0, 0, -1)
	for i, entry in ipairs(state.console_lines) do
		local hl = entry.level == "error" and highlights.console_error or highlights.console_info
		api.nvim_buf_add_highlight(panel.buf, state.stopped_line.ns_id, hl, i, 0, -1)
	end

	-- Setup clickable button keymaps
	setup_console_keymaps(panel.buf)
end

---Normalize file path (handle Windows paths)
---@param path string
---@return string
local function normalize_path(path)
	-- Convert backslashes to forward slashes
	path = path:gsub("\\", "/")

	-- Check if we're running in WSL
	local is_wsl = vim.fn.has("wsl") == 1 or (vim.fn.has("unix") == 1 and vim.fn.filereadable("/proc/version") == 1 and vim.fn.readfile("/proc/version")[1]:lower():find("microsoft") ~= nil)

	if is_wsl then
		-- Running in WSL: Convert Windows paths to WSL paths
		-- C:/Users/... -> /mnt/c/Users/...
		local drive = path:match("^(%a):")
		if drive then
			local drive_lower = drive:lower()
			path = path:gsub("^%a:", "/mnt/" .. drive_lower)
		end
	else
		-- Running natively on Windows or Linux: keep path as-is
		-- Just ensure consistent slashes
	end

	return path
end

---Highlight stopped line in source buffer
---@param filePath string
---@param line number
local function highlight_stopped_line(filePath, line)
	-- Clear previous highlight
	M.clear_stopped_line()

	-- Normalize path
	filePath = normalize_path(filePath)

	-- Find or open the file buffer
	local bufnr = vim.fn.bufnr(filePath)

	-- If not found, try to find by matching real paths or normalized paths
	if bufnr == -1 then
		local uv = vim.uv or vim.loop
		local target_real = uv.fs_realpath(filePath)

		for _, b in ipairs(api.nvim_list_bufs()) do
			local b_name = api.nvim_buf_get_name(b)
			if b_name ~= "" then
				if normalize_path(b_name) == filePath then
					bufnr = b
					break
				end
				if target_real and uv.fs_realpath(b_name) == target_real then
					bufnr = b
					break
				end
			end
		end
	end

	-- Jump to the file and line - find a suitable window first
	local wins = api.nvim_list_wins()
	local target_win = nil
	for _, win in ipairs(wins) do
		local win_buf = api.nvim_win_get_buf(win)
		local buf_name = api.nvim_buf_get_name(win_buf)
		-- Skip debugger panels
		if not buf_name:match("^mlua%-debugger://") then
			target_win = win
			break
		end
	end

	if not target_win then
		-- No suitable window found, cannot jump
		return
	end

	-- If buffer not found, we need to open the file
	if bufnr == -1 or not api.nvim_buf_is_valid(bufnr) then
		-- Check if file exists
		local uv = vim.uv or vim.loop
		local stat = uv.fs_stat(filePath)
		if not stat then
			vim.notify("Debug: File not found: " .. filePath, vim.log.levels.WARN)
			return
		end

		-- Switch to target window and open the file using :edit
		api.nvim_set_current_win(target_win)
		local ok, err = pcall(vim.cmd, "edit " .. vim.fn.fnameescape(filePath))
		if not ok then
			vim.notify("Debug: Failed to open file: " .. tostring(err), vim.log.levels.ERROR)
			return
		end
		bufnr = api.nvim_get_current_buf()
	else
		-- Buffer exists, just switch to it
		api.nvim_set_current_win(target_win)
		if api.nvim_win_get_buf(target_win) ~= bufnr then
			api.nvim_win_set_buf(target_win, bufnr)
		end
	end

	if not api.nvim_buf_is_valid(bufnr) then
		return
	end

	-- Ensure line is within buffer bounds
	local line_count = api.nvim_buf_line_count(bufnr)
	if line > line_count then
		line = line_count
	elseif line < 1 then
		line = 1
	end

	-- Set cursor to the stopped line
	pcall(api.nvim_win_set_cursor, target_win, { line, 0 })

	-- Center the view on the stopped line
	vim.cmd("normal! zz")

	-- Add highlight with virtual text background
	state.stopped_line.bufnr = bufnr
	state.stopped_line.line = line

	-- Highlight the entire line with background color
	state.stopped_line.extmark_id = api.nvim_buf_set_extmark(bufnr, state.stopped_line.ns_id, line - 1, 0, {
		end_row = line - 1,
		end_col = 0,
		line_hl_group = highlights.stopped_line,
		virt_text = { { " ● STOPPED", highlights.stack_current } },
		virt_text_pos = "eol",
		priority = 1000,
	})
end

---Clear stopped line highlight
function M.clear_stopped_line()
	-- Ensure namespace exists
	if not state.stopped_line.ns_id then
		state.stopped_line.ns_id = api.nvim_create_namespace("mlua_debugger_stopped")
	end

	-- Clear from tracked buffer
	if state.stopped_line.bufnr and api.nvim_buf_is_valid(state.stopped_line.bufnr) then
		api.nvim_buf_clear_namespace(state.stopped_line.bufnr, state.stopped_line.ns_id, 0, -1)
	end

	-- Also clear from all non-panel buffers in case of path mismatch
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_valid(buf) and api.nvim_buf_is_loaded(buf) then
			local buf_name = api.nvim_buf_get_name(buf)
			-- Skip debugger panel buffers
			if not buf_name:match("^mlua%-debugger://") then
				api.nvim_buf_clear_namespace(buf, state.stopped_line.ns_id, 0, -1)
			end
		end
	end

	state.stopped_line.bufnr = nil
	state.stopped_line.line = nil
	state.stopped_line.extmark_id = nil
end

---Open the debug UI
---Layout:
---  +------------------+------------------+
---  |   Code (main)    |   Variables      |
---  +------------------+------------------+
---  |   Console        |   Stack Trace    |
---  +------------------+------------------+
function M.open()
	if M.is_open() then
		return
	end

	local cur_win = api.nvim_get_current_win()

	-- Calculate dimensions
	local side_width = M.config.width
	local bottom_height = M.config.height
	local environment_height = 3

	-- Open Variables panel on the right side of main editor
	vim.cmd("botright " .. side_width .. "vsplit")
	state.panels.variables.win = api.nvim_get_current_win()
	if not state.panels.variables.buf or not api.nvim_buf_is_valid(state.panels.variables.buf) then
		state.panels.variables.buf = create_panel_buffer("variables")
	end
	api.nvim_win_set_buf(state.panels.variables.win, state.panels.variables.buf)
	configure_panel_window(state.panels.variables.win, { winfixwidth = true })

	-- Split below variables for watches (same width as variables)
	vim.cmd("belowright " .. bottom_height .. "split")
	state.panels.watches.win = api.nvim_get_current_win()
	if not state.panels.watches.buf or not api.nvim_buf_is_valid(state.panels.watches.buf) then
		state.panels.watches.buf = create_panel_buffer("watches")
	end
	api.nvim_win_set_buf(state.panels.watches.win, state.panels.watches.buf)
	configure_panel_window(state.panels.watches.win, { winfixwidth = true, winfixheight = true })

	-- Split below watches for the Environment view from the VS Code extension
	vim.cmd("belowright " .. environment_height .. "split")
	state.panels.environment.win = api.nvim_get_current_win()
	if not state.panels.environment.buf or not api.nvim_buf_is_valid(state.panels.environment.buf) then
		state.panels.environment.buf = create_panel_buffer("environment")
	end
	api.nvim_win_set_buf(state.panels.environment.win, state.panels.environment.buf)
	configure_panel_window(state.panels.environment.win, { winfixwidth = true, winfixheight = true })

	-- Split below environment for stack trace (same width as variables)
	vim.cmd("belowright " .. bottom_height .. "split")
	state.panels.stack.win = api.nvim_get_current_win()
	if not state.panels.stack.buf or not api.nvim_buf_is_valid(state.panels.stack.buf) then
		state.panels.stack.buf = create_panel_buffer("stack")
	end
	api.nvim_win_set_buf(state.panels.stack.win, state.panels.stack.buf)
	configure_panel_window(state.panels.stack.win, { winfixwidth = true, winfixheight = true })

	-- Go back to main code window and open console at bottom (same width as code)
	api.nvim_set_current_win(cur_win)
	vim.cmd("belowright " .. bottom_height .. "split")
	state.panels.console.win = api.nvim_get_current_win()
	if not state.panels.console.buf or not api.nvim_buf_is_valid(state.panels.console.buf) then
		state.panels.console.buf = create_panel_buffer("console")
	end
	api.nvim_win_set_buf(state.panels.console.win, state.panels.console.buf)
	configure_panel_window(state.panels.console.win, { winfixheight = true })
	-- Set clickable winbar for fixed button row at top
	api.nvim_win_set_option(state.panels.console.win, "winbar", console_winbar)

	-- Return to original window
	api.nvim_set_current_win(cur_win)

	-- Initial render
	render_stack_trace()
	render_variables()
	render_watches()
	render_environment()
	render_console()
end

---Close the debug UI
function M.close()
	M.clear_stopped_line()
	close_panel_window("stack")
	close_panel_window("variables")
	close_panel_window("watches")
	close_panel_window("environment")
	close_panel_window("console")
end

---Toggle the debug UI
function M.toggle()
	if M.is_open() then
		M.close()
	else
		M.open()
	end
end

---Check if UI is open
---@return boolean
function M.is_open()
	for _, panel in pairs(state.panels) do
		if panel.win and api.nvim_win_is_valid(panel.win) then
			return true
		end
	end
	return false
end

---Update UI on debug event
---@param event string
---@param body table|nil
function M.on_event(event, body)
	if event == "continued" then
		-- Clear stopped line when execution continues
		vim.schedule(function()
			M.clear_stopped_line()
			state.current_exec_space = nil
			state.current_stack_frame_id = nil
			state.scopes = nil
			state.expanded_references = {}
			clear_watch_results()
			render_stack_trace()
			render_variables()
			render_watches()
			render_environment()
		end)
	elseif event == "stopped" then
		-- Get stack trace and update panels
		local trace = adapter.getStackTrace()
		state.current_exec_space = trace.execSpace
		state.current_stack_frame_id = nil
		render_stack_trace()
		render_environment()

		-- Highlight stopped line
		if trace.totalFrames > 0 then
			local top_frame = trace.stackFrames[1]
			state.current_stack_frame_id = top_frame.id
			if top_frame.source and top_frame.source.path then
				highlight_stopped_line(top_frame.source.path, top_frame.line)
			end
			refresh_watches(top_frame.id)

			-- Fetch and display scopes/variables
			adapter.getScopes(top_frame.id, function(result)
				if result and result.scopes then
					local scopes_with_vars = {}
					local pending = #result.scopes
					
					-- Initialize scopes list
					for i, scope in ipairs(result.scopes) do
						scopes_with_vars[i] = {
							name = scope.name,
							variablesReference = scope.variablesReference,
							variables = {}
						}
					end
					
					if pending == 0 then
						state.scopes = scopes_with_vars
						vim.schedule(function()
							render_variables()
						end)
						return
					end

					for i, scope in ipairs(result.scopes) do
						adapter.getVariables(scope.variablesReference, function(vars_result)
							scopes_with_vars[i].variables = vars_result and vars_result.variables or {}
							pending = pending - 1
							if pending == 0 then
								state.scopes = scopes_with_vars
								vim.schedule(function()
									render_variables()
								end)
							end
						end)
					end
				end
			end)
		end

		M.log("info", "Execution stopped")
	elseif event == "terminated" then
		vim.schedule(function()
			M.clear_stopped_line()
			state.current_exec_space = nil
			state.current_stack_frame_id = nil
			clear_watch_results()
			render_stack_trace()
			render_environment()
			state.scopes = nil
			state.expanded_references = {}
			render_variables()
			render_watches()
			M.log("info", "Debug session terminated")
		end)
	end
end

---Log message to console
---@param level string "info" | "error"
---@param message string
function M.log(level, message)
	local timestamp = os.date("%H:%M:%S")
	table.insert(state.console_lines, {
		text = string.format("[%s] %s", timestamp, message),
		level = level,
	})

	-- Keep only last 100 lines
	while #state.console_lines > 100 do
		table.remove(state.console_lines, 1)
	end

	render_console()

	-- Auto-scroll to bottom if console is open
	local panel = state.panels.console
	if panel.win and api.nvim_win_is_valid(panel.win) and panel.buf then
		local line_count = api.nvim_buf_line_count(panel.buf)
		pcall(api.nvim_win_set_cursor, panel.win, { line_count, 0 })
	end
end

---Clear console
function M.clear_console()
	state.console_lines = {}
	render_console()
end

---Add a watch expression
---@param expression string
function M.add_watch(expression)
	if not expression or expression == "" then
		vim.notify("Usage: :MluaDebug watchadd <expression>", vim.log.levels.WARN)
		return
	end

	table.insert(state.watches, {
		expression = expression,
	})
	refresh_watches(nil)
	M.log("info", "Watch added: " .. expression)
end

---Remove a watch expression by one-based index
---@param index number
function M.remove_watch(index)
	if not index or index < 1 or index > #state.watches then
		vim.notify("Usage: :MluaDebug watchremove <index>", vim.log.levels.WARN)
		return
	end

	local removed = table.remove(state.watches, index)
	render_watches()
	M.log("info", "Watch removed: " .. removed.expression)
end

---Clear all watch expressions
function M.clear_watches()
	state.watches = {}
	render_watches()
	M.log("info", "Watches cleared")
end

---Refresh all watch expressions
function M.refresh_watches()
	refresh_watches(nil)
end

---Setup the UI module
---@param opts MluaDebuggerUIConfig|nil
---@param deprecated_commands boolean|nil Whether to register deprecated commands
function M.setup(opts, deprecated_commands)
	M.config = vim.tbl_deep_extend("force", default_config, opts or {})
	setup_highlights()

	-- Deprecated UI command aliases (only if enabled)
	if deprecated_commands ~= false then
		local function create_deprecated_ui_alias(old_name, new_subcmd, handler)
			api.nvim_create_user_command(old_name, function(cmd_opts)
				vim.notify(
					string.format(":%s is deprecated and will be removed in a future version. Use :MluaDebug %s instead.", old_name, new_subcmd),
					vim.log.levels.WARN
				)
				handler(cmd_opts)
			end, { nargs = "*", desc = string.format("[Deprecated] Use :MluaDebug %s instead", new_subcmd) })
		end

		create_deprecated_ui_alias("MluaDebugUIOpen", "uiopen", function() M.open() end)
		create_deprecated_ui_alias("MluaDebugUIClose", "uiclose", function() M.close() end)
		create_deprecated_ui_alias("MluaDebugUIToggle", "uitoggle", function() M.toggle() end)
		create_deprecated_ui_alias("MluaDebugUIClear", "uiclear", function() M.clear_console() end)
		create_deprecated_ui_alias("MluaDebugEvaluate", "eval", function(cmd_opts)
			local expr = cmd_opts.args
			if expr == "" then
				vim.notify("Usage: MluaDebugEvaluate <expression>", vim.log.levels.ERROR)
				return
			end
			
			adapter.evaluate(expr, nil, nil, function(result)
				vim.schedule(function()
					if result.result then
						M.log("info", string.format("Eval: %s = %s", expr, result.result))
					else
						M.log("error", string.format("Eval failed: %s", expr))
					end
				end)
			end)
		end)
	end
end

return M

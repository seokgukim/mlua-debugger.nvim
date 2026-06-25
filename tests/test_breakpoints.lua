-- Test breakpoint functionality
local mlua = require("mlua-debugger")

local function assert_eq(expected, actual, msg)
	if expected ~= actual then
		error(string.format("%s: expected %s, got %s", msg or "Assertion failed", vim.inspect(expected), vim.inspect(actual)))
	end
end

local function assert_table_eq(expected, actual, msg)
	if vim.inspect(expected) ~= vim.inspect(actual) then
		error(string.format("%s: expected %s, got %s", msg or "Assertion failed", vim.inspect(expected), vim.inspect(actual)))
	end
end

local tests = {}

local function with_test_buffer(file_path, fn)
	local buf = vim.api.nvim_create_buf(true, false)
	vim.api.nvim_buf_set_name(buf, file_path)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line 1", "line 2", "line 3" })
	vim.api.nvim_set_current_buf(buf)
	vim.api.nvim_win_set_cursor(0, { 2, 0 })
	fn(buf)
	vim.api.nvim_buf_delete(buf, { force = true })
end

function tests.test_get_breakpoints_empty()
	mlua.setup()
	local bps = mlua.getBreakpoints("/nonexistent/file.mlua")
	assert_table_eq({}, bps, "Empty breakpoints for non-existent file")
	print("✓ test_get_breakpoints_empty passed")
end

function tests.test_clear_breakpoints()
	mlua.setup()
	mlua.clearBreakpoints()
	-- Should not error even when no breakpoints exist
	print("✓ test_clear_breakpoints passed")
end

function tests.test_is_connected_initial()
	mlua.setup()
	local connected = mlua.isConnected()
	assert_eq(false, connected, "Should not be connected initially")
	print("✓ test_is_connected_initial passed")
end

function tests.test_toggle_breakpoint_tracks_extended_breakpoint()
	mlua.setup()
	mlua.clearBreakpoints()
	local file_path = "/tmp/mlua-debugger-toggle-test.mlua"
	with_test_buffer(file_path, function()
		mlua.toggleBreakpoint()
		local lines = mlua.getBreakpoints(file_path)
		local bps = mlua.getBreakpointDetails(file_path)
		assert_eq(1, #lines, "Breakpoint line count")
		assert_eq(2, lines[1], "Backward-compatible breakpoint line")
		assert_eq(1, #bps, "Breakpoint count")
		assert_eq(2, bps[1].line, "Breakpoint line")
		assert_eq("", bps[1].condition, "Breakpoint condition")
		assert_eq("", bps[1].hitCondition, "Breakpoint hit condition")
		assert_eq("", bps[1].logMessage, "Breakpoint log message")
	end)
	mlua.clearBreakpoints()
	print("✓ test_toggle_breakpoint_tracks_extended_breakpoint passed")
end

function tests.test_conditional_breakpoint()
	mlua.setup()
	mlua.clearBreakpoints()
	local file_path = "/tmp/mlua-debugger-conditional-test.mlua"
	with_test_buffer(file_path, function()
		mlua.setConditionalBreakpoint("x > 1")
		local bps = mlua.getBreakpointDetails(file_path)
		assert_eq(1, #bps, "Breakpoint count")
		assert_eq(2, bps[1].line, "Breakpoint line")
		assert_eq("x > 1", bps[1].condition, "Breakpoint condition")
	end)
	mlua.clearBreakpoints()
	print("✓ test_conditional_breakpoint passed")
end

function tests.test_hit_condition_breakpoint()
	mlua.setup()
	mlua.clearBreakpoints()
	local file_path = "/tmp/mlua-debugger-hit-condition-test.mlua"
	with_test_buffer(file_path, function()
		mlua.setHitConditionBreakpoint("3")
		local bps = mlua.getBreakpointDetails(file_path)
		assert_eq(1, #bps, "Breakpoint count")
		assert_eq(2, bps[1].line, "Breakpoint line")
		assert_eq("3", bps[1].hitCondition, "Breakpoint hit condition")
	end)
	mlua.clearBreakpoints()
	print("✓ test_hit_condition_breakpoint passed")
end

function tests.test_logpoint()
	mlua.setup()
	mlua.clearBreakpoints()
	local file_path = "/tmp/mlua-debugger-logpoint-test.mlua"
	with_test_buffer(file_path, function()
		mlua.setLogpoint("x changed")
		local bps = mlua.getBreakpointDetails(file_path)
		assert_eq(1, #bps, "Breakpoint count")
		assert_eq(2, bps[1].line, "Breakpoint line")
		assert_eq("x changed", bps[1].logMessage, "Breakpoint log message")
	end)
	mlua.clearBreakpoints()
	print("✓ test_logpoint passed")
end

function tests.test_set_breakpoints_returns_numeric_lines_for_extended_breakpoints()
	mlua.setup()
	local adapter = require("mlua-debugger.adapter")
	local session_upvalue_index
	local original_session

	for i = 1, 20 do
		local name, value = debug.getupvalue(adapter.setBreakpoints, i)
		if name == "session" then
			session_upvalue_index = i
			original_session = value
			break
		end
	end

	assert_eq("number", type(session_upvalue_index), "Adapter session upvalue")
	debug.setupvalue(adapter.setBreakpoints, session_upvalue_index, {
		socket = {
			write = function() end,
		},
		pendingBreakpoints = {},
	})

	local ok, result = pcall(function()
		return adapter.setBreakpoints("/tmp/mlua-debugger-direct-test.mlua", {
			{
				line = 7,
				condition = "x > 1",
			},
		})
	end)
	debug.setupvalue(adapter.setBreakpoints, session_upvalue_index, original_session)
	if not ok then
		error(result)
	end

	assert_eq(1, #result.breakpoints, "Breakpoint count")
	assert_eq(7, result.breakpoints[1].line, "Verified breakpoint line")
	print("✓ test_set_breakpoints_returns_numeric_lines_for_extended_breakpoints passed")
end

function tests.test_watch_commands_work_before_ui_open()
	mlua.setup({ deprecated_commands = false })
	mlua.ui.clear_watches()
	mlua.ui.add_watch("x")
	mlua.ui.refresh_watches()
	mlua.ui.clear_watches()
	print("✓ test_watch_commands_work_before_ui_open passed")
end

-- Run all tests
local function run_tests()
	local passed = 0
	local failed = 0

	for name, test_fn in pairs(tests) do
		local ok, err = pcall(test_fn)
		if ok then
			passed = passed + 1
		else
			failed = failed + 1
			print(string.format("✗ %s failed: %s", name, err))
		end
	end

	print(string.format("\n%d passed, %d failed", passed, failed))
	if failed > 0 then
		vim.cmd("cq 1")
	end
end

run_tests()

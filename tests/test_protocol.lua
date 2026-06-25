-- Test protocol module
local protocol = require("mlua-debugger.protocol")

local function assert_eq(expected, actual, msg)
	if expected ~= actual then
		error(string.format("%s: expected %s, got %s", msg or "Assertion failed", vim.inspect(expected), vim.inspect(actual)))
	end
end

local function assert_not_nil(val, msg)
	if val == nil then
		error(msg or "Expected non-nil value")
	end
end

local function read_int32_le(data, offset)
	local b1, b2, b3, b4 = data:byte(offset, offset + 3)
	return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216, offset + 4
end

local function read_string(data, offset, length)
	return data:sub(offset, offset + length - 1), offset + length
end

local function deserialize_set_breakpoints(data)
	local header = protocol.deserializeHeader(data)
	local offset = protocol.HEADER_SIZE + 1
	local file_path_length
	file_path_length, offset = read_int32_le(data, offset)
	local file_path
	file_path, offset = read_string(data, offset, file_path_length)
	local breakpoint_count
	breakpoint_count, offset = read_int32_le(data, offset)
	local breakpoints = {}

	for _ = 1, breakpoint_count do
		local line
		line, offset = read_int32_le(data, offset)
		local condition_length
		condition_length, offset = read_int32_le(data, offset)
		local condition
		condition, offset = read_string(data, offset, condition_length)
		local hit_condition_length
		hit_condition_length, offset = read_int32_le(data, offset)
		local hit_condition
		hit_condition, offset = read_string(data, offset, hit_condition_length)
		local log_message_length
		log_message_length, offset = read_int32_le(data, offset)
		local log_message
		log_message, offset = read_string(data, offset, log_message_length)

		table.insert(breakpoints, {
			line = line,
			condition = condition,
			hitCondition = hit_condition,
			logMessage = log_message,
		})
	end

	return {
		header = header,
		filePath = file_path,
		breakpoints = breakpoints,
		finalOffset = offset,
	}
end

local tests = {}

function tests.test_protocol_module_exists()
	assert_not_nil(protocol, "Protocol module should exist")
	print("✓ test_protocol_module_exists passed")
end

function tests.test_protocol_has_required_functions()
	-- Check for expected functions in protocol module
	assert_eq("table", type(protocol), "Protocol should be a table")
	print("✓ test_protocol_has_required_functions passed")
end

function tests.test_set_breakpoints_serializes_extended_breakpoint_shape()
	local data = protocol.createSetBreakpoints("/tmp/test.mlua", { 10 })
	local decoded = deserialize_set_breakpoints(data)

	assert_eq(protocol.MessageType.SetBreakpoints, decoded.header.messageType, "Message type")
	assert_eq(#data, decoded.header.totalLength, "Total length")
	assert_eq("/tmp/test.mlua", decoded.filePath, "File path")
	assert_eq(1, #decoded.breakpoints, "Breakpoint count")
	assert_eq(10, decoded.breakpoints[1].line, "Line")
	assert_eq("", decoded.breakpoints[1].condition, "Condition")
	assert_eq("", decoded.breakpoints[1].hitCondition, "Hit condition")
	assert_eq("", decoded.breakpoints[1].logMessage, "Log message")
	assert_eq(#data + 1, decoded.finalOffset, "Read full message")
	print("✓ test_set_breakpoints_serializes_extended_breakpoint_shape passed")
end

function tests.test_set_breakpoints_serializes_conditions_and_logpoints()
	local data = protocol.createSetBreakpoints("/tmp/test.mlua", {
		{
			line = 20,
			condition = "x > 1",
			hitCondition = "3",
			logMessage = "x changed",
		},
	})
	local decoded = deserialize_set_breakpoints(data)

	assert_eq(1, #decoded.breakpoints, "Breakpoint count")
	assert_eq(20, decoded.breakpoints[1].line, "Line")
	assert_eq("x > 1", decoded.breakpoints[1].condition, "Condition")
	assert_eq("3", decoded.breakpoints[1].hitCondition, "Hit condition")
	assert_eq("x changed", decoded.breakpoints[1].logMessage, "Log message")
	assert_eq(#data + 1, decoded.finalOffset, "Read full message")
	print("✓ test_set_breakpoints_serializes_conditions_and_logpoints passed")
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

local M = {}
-- modeled after (copypasted with minimal changes from) neotest/lib/treesitter/init.lua

local config = require("neotest-gtest.config")
local nio = require("nio")
local files = require("neotest.lib").files
local ts_lib = require("neotest.lib").treesitter
local types = require("neotest.types")
local test_kinds = require("neotest-gtest.test_kinds")

local Tree = types.Tree

-- treesitter matches TEST macros as function definitions
-- treesitter cannot possibly know about macros defined in other files, so this
-- is the best we can do. It works pretty well though.
-- under C standard, they are valid definitions with implicit int return type
-- (and with proper compiler flags the CPP code should also compile which should
--  mean that treesitter should continue to parse these as function definitions)
-- Thus, we match all function definitions that meet ALL of the following criteria:
-- * Named TEST/TEST_F/TEST_P/TYPED_TEST/TYPED_TEST_P (#any-of)
-- * Do not declare a return type (!type)
-- * Only have two parameters, ignoring comments
-- * Both parameters are unnamed
-- * Both parameters' type is a simple type_identifier, i.e., no references
--   or cv-qualifiers or templates
-- The first parameter is the test suite, the second one is the test case
-- The name of the "function" is the test kind.
-- Parameters are checked in Lua: anchors around quantified (comment)* nodes
-- behave differently across tree-sitter versions.
local TREESITTER_GTEST_QUERY = vim.treesitter.query.parse(
  "cpp",
  [[
  ((function_definition
    declarator: (
        function_declarator
          declarator: (identifier) @test.kind
          parameters: (parameter_list) @test.parameters
      )
      !type
  )
  (#any-of? @test.kind "TEST" "TEST_F" "TEST_P" "TYPED_TEST" "TYPED_TEST_P"))
  @test.definition
]]
)

---Returns the type names of the two parameters of a TEST macro, or nil if the
---parameter list does not look like one.
---@param parameters TSNode
---@param source string
---@return string?, string?
local function macro_arguments(parameters, source)
  local names = {}
  for child in parameters:iter_children() do
    if child:named() and child:type() ~= "comment" then
      local type_node = child:field("type")[1]
      if
        child:type() ~= "parameter_declaration"
        or child:field("declarator")[1] ~= nil
        or type_node == nil
        or type_node:type() ~= "type_identifier"
      then
        return nil
      end
      names[#names + 1] = vim.treesitter.get_node_text(type_node, source)
    end
  end
  if #names ~= 2 then
    return nil
  end
  return names[1], names[2]
end

local function add_reverse_lookup(tbl)
  local keys = vim.tbl_keys(tbl)
  for _, key in ipairs(keys) do
    tbl[tbl[key]] = key
  end
  return tbl
end

---Extracts test positions from a source using the given query
---@param query vim.treesitter.Query The query to use
---@param source string The text of the source file.
---@param root TSNode The root of the tree
---@return table
---@return table
local function extract_captures(
  query, --@as table
  source,
  root
)
  local namespaces = {}
  local tests = {}
  add_reverse_lookup(query.captures)

  local function get_node(match, capture_name)
    local nodes = match[query.captures[capture_name]]
    if nodes == nil then
      error(vim.inspect({ nodes, match, query.captures, capture_name }))
    end
    return nodes[1]
  end

  local gettext = function(match, capture_name)
    return vim.treesitter.get_node_text(get_node(match, capture_name), source)
  end

  for _, match in query:iter_matches(root, source) do
    local namespace_name, test_name = macro_arguments(get_node(match, "test.parameters"), source)
    if namespace_name == nil then
      goto continue
    end
    local test_kind = gettext(match, "test.kind")
    local test_definition = get_node(match, "test.definition")
    tests[#tests + 1] = {
      name = test_name,
      kind = test_kind,
      namespace = namespace_name,
      range = { test_definition:range() },
    }

    if namespaces[namespace_name] == nil then
      namespaces[namespace_name] = { test_definition:range() }
    else
      local namespace = namespaces[namespace_name]
      local rowstart, colstart, rowend, colend = test_definition:range()
      if rowstart <= namespace[1] then
        namespace[1] = rowstart
        namespace[2] = math.min(colstart, namespace[2])
      end
      if rowend >= namespace[3] then
        namespace[3] = rowend
        namespace[4] = math.max(colend, namespace[4])
      end
    end
    ::continue::
  end
  return namespaces, tests
end

---Create a unique id for a position by concatenating its name with names of its
---parents.
---@param position neotest.Position The position to return an ID for
---@param parents neotest.Position[] Parent positions for the position
local function position_id(position, parents)
  parents = vim.tbl_map(function(pos)
    return pos.name
  end, parents)
  local elements = vim.iter({ position.path, parents, position.name }):flatten():totable()
  return table.concat(elements, "::")
end

-- level is {parent, children...}
-- Each child is in turn also a level
-- Thus, {a, {b, {c}}, {d}, {e, {f}, {g}}} represents a(b(c))(d)(e(f,g))
-- Generated runtime cases form a fourth level below their source declaration.

---Builds a tree from a list of namespaces and tests extracted from
---the file represented by `fileobj`.
---@param fileobj neotest.Position The file to build the tree for
---@param tests any
---@return table
local function build_tree(fileobj, namespaces, tests)
  local tree = { fileobj }
  local namespace2idx = {}
  for name, range in pairs(namespaces) do
    local namespace = {
      type = "namespace",
      path = fileobj.path,
      name = name,
      range = range,
    }
    namespace.id = position_id(namespace, {})
    tree[#tree + 1] = { namespace }
    namespace2idx[name] = #tree
  end

  for _, test in ipairs(tests) do
    local namespace = tree[namespace2idx[test.namespace]]
    local testobj = {
      type = "test",
      path = fileobj.path,
      name = test.name,
      range = test.range,
      extra = { kind = test.kind },
    }
    testobj.id = position_id(testobj, { namespace[1] })
    namespace[#namespace + 1] = testobj
  end
  return tree
end

local function collect_tests(file_path, source, root)
  local path_elems = vim.split(file_path, files.sep, { plain = true })
  local fileobj = {
    id = file_path,
    type = "file",
    path = file_path,
    name = path_elems[#path_elems],
    range = { root:range() },
  }
  local namespaces, tests = extract_captures(TREESITTER_GTEST_QUERY, source, root)
  return build_tree(fileobj, namespaces, tests)
end

local function get_file_language(file_path)
  local ft = files.detect_filetype(file_path)
  return vim.treesitter.language.get_lang(ft)
end

-- Parsed positions per file, as plain lists, keyed by file path. An entry is
-- reused only while the file's size and mtime are unchanged.
--
-- This misses an edit that keeps both, such as a timestamp-preserving copy
-- (`cp -p`, `rsync -t`, `touch -r`) of a same-sized file. Executable tracking
-- relies on the same stat signature, so the two agree.
local source_cache = {}

---@param stat table? result of `fs_stat`
---@return string? signature of the file's size and mtime
local function stat_signature(stat)
  if stat == nil then
    return nil
  end

  return string.format("%d:%d:%d", stat.size, stat.mtime.sec, stat.mtime.nsec)
end

local WRAPPED_KINDS = {
  TEST = true,
  TEST_F = true,
  TEST_P = true,
  TYPED_TEST = true,
  TYPED_TEST_P = true,
}

local OPENING = { ["("] = ")", ["["] = "]", ["{"] = "}" }

---Finds the arguments of the call whose opening parenthesis is at `open`.
---@param source string
---@param open integer index of the "("
---@return string[]? first three top-level arguments, trimmed
---@return integer? index of the matching ")"
local function wrapper_call(source, open)
  local args, stack, start = {}, {}, open + 1
  local i = open + 1
  while i <= #source do
    local c = source:sub(i, i)
    if c == "\"" or c == "'" then
      i = i + 1
      while i <= #source and source:sub(i, i) ~= c do
        i = i + (source:sub(i, i) == "\\" and 2 or 1)
      end
    elseif OPENING[c] then
      stack[#stack + 1] = OPENING[c]
    elseif #stack > 0 and c == stack[#stack] then
      stack[#stack] = nil
    elseif #stack == 0 and c == "," and #args < 3 then
      args[#args + 1] = vim.trim(source:sub(start, i - 1))
      start = i + 1
    elseif #stack == 0 and c == ")" then
      return args, i
    end
    i = i + 1
  end
end

---Rewrites calls of wrapper macros as the Google Test macro they forward to.
---
---A wrapper such as `MY_TEST_WITH(TEST_F, Suite, Name, extra...)` followed by a
---body is not a function definition to Treesitter, so the parser would not see
---the test. The call is replaced by `TEST_F(Suite, Name)` and padded with spaces,
---so every position in the file stays where it was.
---@param source string
---@param wrappers string[] names of wrapper macros: (kind, suite, name, ...)
---@return string
function M._unwrap_macros(source, wrappers)
  for _, wrapper in ipairs(wrappers) do
    local pieces, from = {}, 1
    local search = 1
    while true do
      local first, last = source:find("%f[%w_]" .. vim.pesc(wrapper) .. "%s*%(", search)
      if first == nil then
        break
      end

      local args, close = wrapper_call(source, last)
      search = last + 1
      if args ~= nil and #args == 3 and WRAPPED_KINDS[args[1]] then
        local replacement = string.format("%s(%s, %s)", args[1], args[2], args[3])
        local original = source:sub(first, close)
        if #replacement <= #original then
          -- Spaces replace everything but newlines, which keep the rows intact.
          local padding = original:sub(#replacement + 1):gsub("[^\n]", " ")
          pieces[#pieces + 1] = source:sub(from, first - 1)
          pieces[#pieces + 1] = replacement .. padding
          from = close + 1
          search = close + 1
        end
      end
    end
    pieces[#pieces + 1] = source:sub(from)
    source = table.concat(pieces)
  end
  return source
end

local function parse_source(file_path, content)
  local lang = get_file_language(file_path)
  content = M._unwrap_macros(content, config.test_macro_wrappers or {})
  local lang_tree = vim.treesitter.get_string_parser(content, lang, nil)
  local treesitter_tree = ts_lib.fast_parse(lang_tree):root()
  return collect_tests(file_path, content, treesitter_tree)
end

local function parse_positions_from_file(file_path)
  -- Stat before reading: an edit between the two leaves an older signature on
  -- newer content, which only costs one extra reparse next time.
  local err, stat = nio.uv.fs_stat(file_path)
  local signature = not err and stat_signature(stat) or nil
  local cached = source_cache[file_path]

  local stale = signature == nil or cached == nil or cached.signature ~= signature
  local content = stale and files.read(file_path) or nil

  -- Callers expect to be back on the main loop, on a hit as well as a miss.
  nio.scheduler()

  if stale then
    cached = { signature = signature, positions = parse_source(file_path, content) }
    source_cache[file_path] = cached
  end

  -- Hand out a copy so that no caller can change what later calls return.
  return Tree.from_list(vim.deepcopy(cached.positions), function(pos)
    return pos.id
  end)
end

---Add compiled cases to an already parsed source tree.
---@param source_tree neotest.Tree
---@param runtime_by_source table<string, string[]>
---@return neotest.Tree
function M.enrich_positions(source_tree, runtime_by_source)
  if next(runtime_by_source) == nil then
    return source_tree
  end

  local positions = source_tree:to_list()
  for i = 2, #positions do
    local namespace = positions[i]
    for j = 2, #namespace do
      local source = namespace[j]
      local test = source[1]
      local names = runtime_by_source[test.id]
      if test_kinds.is_generated(test.extra.kind) and names then
        for _, runtime_name in ipairs(names) do
          source[#source + 1] = {
            id = test.id .. "::" .. runtime_name,
            type = "test",
            path = test.path,
            name = runtime_name,
            range = test.range,
            extra = { kind = test.extra.kind, runtime_name = runtime_name },
          }
        end
      end
    end
  end

  return Tree.from_list(positions, function(pos)
    return pos.id
  end)
end

function M.parse_positions(file_path, runtime_by_source)
  -- throttle: can cause very high CPU load for large projects and freeze
  nio.sleep(config.parsing_throttle_ms)
  local source_tree = parse_positions_from_file(file_path)
  if runtime_by_source then
    return M.enrich_positions(source_tree, runtime_by_source)
  end
  return source_tree
end

return M

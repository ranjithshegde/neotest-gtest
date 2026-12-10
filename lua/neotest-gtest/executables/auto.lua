local nio = require("nio")
local neotest = require("neotest")
local ctest = require("neotest-gtest.executables.ctest")
local GlobalRegistry = require("neotest-gtest.executables.global_registry")
local refresh = require("neotest-gtest.executables.refresh")

-- Maps source files to their executable from ctest, without `:ConfigureGtestAll`.
-- Discovery asks for files that have no executable, or whose executable is gone.
-- Requests are collected and handled together, so one ctest run serves many files.

local ADAPTER_PREFIX = "neotest-gtest:"
local DEBOUNCE_MS = 500
local CACHE_MS = 30000
-- A file that could not be mapped is tried again later, for instance once a
-- rebuild has produced its binary.
local RETRY_MS = 300000

local M = {}

local pending = {} -- root -> set of files
local scheduled = {} -- root -> true while a batch waits for its debounce
local attempted = {} -- file -> time of the last attempt; cleared when it gets mapped
local cache = { db = {}, ctest = {}, at = 0 }

local function now_ms()
  return vim.uv.hrtime() / 1e6
end

-- ctest output is reused for a while, since it costs a process and a large decode.
local function fresh_cache()
  if now_ms() - cache.at > CACHE_MS then
    cache = { db = {}, ctest = {}, at = now_ms() }
  end
  return cache
end

---Maps the given files and saves the result once.
---@param root string
---@param files table<string, boolean>
---@param deps? {tree: neotest.Tree?, registry: table?, resolve: function?, rediscover: function?, cache: table?}
---@return table<string, string> file -> executable that was newly mapped
function M._map(root, files, deps)
  deps = deps or {}
  local tree = deps.tree or (neotest.state and neotest.state.positions(ADAPTER_PREFIX .. root))
  if tree == nil then
    -- The tree is not built yet; the next discovery asks again.
    for file in pairs(files) do
      attempted[file] = nil
    end
    return {}
  end

  local registry = deps.registry or GlobalRegistry:for_dir(root)
  local resolve = deps.resolve
    or function(file, node, shared)
      return ctest.resolve_file(file, ctest.tests_in_file(node), shared)
    end
  local shared = deps.cache or fresh_cache()
  local mapped = {}

  for file in pairs(files) do
    local node = tree:get_key(file)
    local current = registry:configured_executable_for(file)
    if node == nil then
      attempted[file] = nil
    elseif current ~= nil and vim.uv.fs_stat(current) then
      -- Configured since it was requested. A working mapping is never replaced.
      attempted[file] = nil
    else
      local ok, exe = pcall(resolve, file, node, shared)
      -- An unchanged mapping to a binary that is not built yet is left as it is:
      -- rediscovering would only ask for the same file again.
      if ok and exe ~= nil and exe ~= current then
        registry:update_executable(file, exe, { flush = false })
        mapped[file] = exe
        attempted[file] = nil
      end
    end
    nio.scheduler()
  end

  if next(mapped) ~= nil then
    registry:flush()
    local sources = {}
    for file in pairs(mapped) do
      sources[file] = true
    end
    (deps.rediscover or refresh.rediscover)(sources)
  end

  return mapped
end

---Ask for `file` to be mapped. Cheap, and a failed file waits before it is tried again.
---@param root string
---@param file string
function M.request(root, file)
  local last = attempted[file]
  if last and now_ms() - last < RETRY_MS then
    return
  end

  attempted[file] = now_ms()
  pending[root] = pending[root] or {}
  pending[root][file] = true

  if scheduled[root] then
    return
  end

  scheduled[root] = true
  vim.defer_fn(function()
    local files = pending[root] or {}
    pending[root], scheduled[root] = nil, nil

    nio.run(function()
      M._map(root, files)
    end, function(ok, err)
      if not ok then
        vim.schedule(function()
          vim.notify("neotest-gtest: " .. tostring(err), vim.log.levels.WARN)
        end)
      end
    end)
  end, DEBOUNCE_MS)
end

---intended for tests only
function M._reset_schedule(root)
  pending[root], scheduled[root] = nil, nil
end

---intended for tests only
function M._reset()
  pending, scheduled, attempted = {}, {}, {}
  cache = { db = {}, ctest = {}, at = 0 }
end

return M

local assert = require("luassert")
local it = require("nio").tests.it

local auto = require("neotest-gtest.executables.auto")

local ROOT = "/root"
local FILE = "/root/test_a.cpp"

local function fake_tree(files)
  return {
    get_key = function(_, id)
      return files[id]
    end,
  }
end

local function fake_registry()
  local registry = { updates = {}, flushes = 0 }

  function registry:update_executable(file, exe, opts)
    self.updates[#self.updates + 1] = { file = file, exe = exe, opts = opts }
  end

  function registry:configured_executable_for(file)
    return self.configured and self.configured[file]
  end

  function registry:flush()
    self.flushes = self.flushes + 1
  end

  return registry
end

describe("automatic configuration", function()
  before_each(function()
    auto._reset()
  end)

  it("maps requested files and writes the mapping once", function()
    local registry = fake_registry()
    local rediscovered
    local files = { [FILE] = true, ["/root/test_b.cpp"] = true }

    local mapped = auto._map(ROOT, files, {
      tree = fake_tree({ [FILE] = {}, ["/root/test_b.cpp"] = {} }),
      registry = registry,
      resolve = function()
        return "/build/bin"
      end,
      rediscover = function(sources)
        rediscovered = sources
      end,
      cache = {},
    })

    assert.equals("/build/bin", mapped[FILE])
    assert.equals(2, #registry.updates)
    assert.is_false(registry.updates[1].opts.flush)
    assert.equals(1, registry.flushes)
    assert.is_true(rediscovered[FILE])
  end)

  it("never replaces a mapping whose binary exists", function()
    local binary = assert(vim.fn.tempname())
    require("neotest.lib").files.write(binary, "built")
    local registry = fake_registry()
    registry.configured = { [FILE] = binary }
    local resolved = false

    local mapped = auto._map(ROOT, { [FILE] = true }, {
      tree = fake_tree({ [FILE] = {} }),
      registry = registry,
      resolve = function()
        resolved = true
        return "/build/other"
      end,
      rediscover = function() end,
      cache = {},
    })

    assert.are.same({}, mapped)
    assert.is_false(resolved)
    assert.equals(0, #registry.updates)
  end)

  it("does not remap a file to the binary it already has", function()
    local registry = fake_registry()
    registry.configured = { [FILE] = "/build/bin" }
    local rediscovered = false

    local mapped = auto._map(ROOT, { [FILE] = true }, {
      tree = fake_tree({ [FILE] = {} }),
      registry = registry,
      resolve = function()
        return "/build/bin"
      end,
      rediscover = function()
        rediscovered = true
      end,
      cache = {},
    })

    assert.are.same({}, mapped)
    assert.equals(0, #registry.updates)
    assert.is_false(rediscovered)
  end)

  it("leaves files that ctest cannot resolve unmapped and does not write", function()
    local registry = fake_registry()
    local rediscovered = false

    local mapped = auto._map(ROOT, { [FILE] = true }, {
      tree = fake_tree({ [FILE] = {} }),
      registry = registry,
      resolve = function()
        return nil
      end,
      rediscover = function()
        rediscovered = true
      end,
      cache = {},
    })

    assert.are.same({}, mapped)
    assert.equals(0, registry.flushes)
    assert.is_false(rediscovered)
  end)

  it("survives a resolver that raises", function()
    local registry = fake_registry()

    local mapped = auto._map(ROOT, { [FILE] = true }, {
      tree = fake_tree({ [FILE] = {} }),
      registry = registry,
      resolve = function()
        error("ctest failed")
      end,
      rediscover = function() end,
      cache = {},
    })

    assert.are.same({}, mapped)
  end)

  it("skips files that are not in the tree yet", function()
    local registry = fake_registry()

    local mapped = auto._map(ROOT, { [FILE] = true }, {
      tree = fake_tree({}),
      registry = registry,
      resolve = function()
        error("must not be called")
      end,
      rediscover = function() end,
      cache = {},
    })

    assert.are.same({}, mapped)
    assert.equals(0, #registry.updates)
  end)

  it("allows a file to be requested again after its tree was missing", function()
    local scheduled = 0
    local real_defer = vim.defer_fn
    vim.defer_fn = function()
      scheduled = scheduled + 1
    end

    auto.request(ROOT, FILE)
    auto.request("/other", FILE) -- already tried, so ignored
    auto._map(ROOT, { [FILE] = true }, { registry = fake_registry(), cache = {} })
    auto.request("/other", FILE) -- tried again now that the first attempt was withdrawn

    vim.defer_fn = real_defer
    assert.equals(2, scheduled)
  end)

  it("tries a failed file again only after the retry delay", function()
    local scheduled = 0
    local real_defer = vim.defer_fn
    local real_hrtime = vim.uv.hrtime
    local clock = 0
    vim.defer_fn = function()
      scheduled = scheduled + 1
    end
    vim.uv.hrtime = function()
      return clock * 1e6
    end

    auto.request(ROOT, FILE)
    auto._map(ROOT, { [FILE] = true }, {
      tree = fake_tree({ [FILE] = {} }),
      registry = fake_registry(),
      resolve = function() end,
      cache = {},
    })
    auto._reset_schedule(ROOT)

    clock = 60 * 1000
    auto.request(ROOT, FILE)
    local early = scheduled

    clock = 6 * 60 * 1000
    auto.request(ROOT, FILE)

    vim.defer_fn = real_defer
    vim.uv.hrtime = real_hrtime
    assert.equals(1, early)
    assert.equals(2, scheduled)
  end)

  it("batches requests for one root and tries a file once", function()
    local scheduled = 0
    local real_defer = vim.defer_fn
    vim.defer_fn = function()
      scheduled = scheduled + 1
    end

    auto.request(ROOT, FILE)
    auto.request(ROOT, "/root/test_b.cpp")
    auto.request(ROOT, FILE)

    vim.defer_fn = real_defer
    assert.equals(1, scheduled)
  end)
end)

local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end

local vectors = {
  { "", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" },
  { "abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" },
  {
    "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
    "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
  },
  {
    string.rep("a", 56),
    "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a",
  },
  {
    string.rep("a", 64),
    "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb",
  },
  {
    string.rep("a", 1000),
    "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3",
  },
}

local function verify(module, label)
  for index, vector in ipairs(vectors) do
    assertEqual(module.hex(vector[1]), vector[2], label .. " vector " .. tostring(index))
  end
end

local originalBit32 = _G.bit32
_G.bit32 = nil
local fallback = dofile("sha256.luau")
verify(fallback, "fallback")

local MASK = 0xffffffff
local function u32(value)
  return math.tointeger(value) & MASK
end
local function packArgs(...)
  return table.pack(...)
end
local function band(...)
  local args = packArgs(...)
  local result = u32(args[1])
  for index = 2, args.n do result = result & u32(args[index]) end
  return result
end
local function bxor(...)
  local args = packArgs(...)
  local result = u32(args[1])
  for index = 2, args.n do result = result ~ u32(args[index]) end
  return result
end
local function bnot(value)
  return (~u32(value)) & MASK
end
local function lshift(value, count)
  count = count % 32
  if count == 0 then return u32(value) end
  return (u32(value) << count) & MASK
end
local function rshift(value, count)
  count = count % 32
  if count == 0 then return u32(value) end
  return u32(value) >> count
end
local function rrotate(value, count)
  count = count % 32
  if count == 0 then return u32(value) end
  local v = u32(value)
  return ((v >> count) | (v << (32 - count))) & MASK
end
_G.bit32 = {
  band = band,
  bxor = bxor,
  bnot = bnot,
  lshift = lshift,
  rshift = rshift,
  rrotate = rrotate,
}
local fast = dofile("sha256.luau")
_G.bit32 = originalBit32
verify(fast, "bit32")

print("sha256 tests passed")

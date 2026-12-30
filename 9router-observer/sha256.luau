-- Pure Luau/Lua SHA-256 (hex). Uses bit32 directly on the hot path when the
-- runtime provides it (Luau/Noctalia), and falls back to arithmetic bit
-- operations for plain Lua tests.

local MASK = 4294967296
local bitlib = type(bit32) == "table" and bit32 or nil

local function norm(value)
  return value % MASK
end

local function bandFallback(a, b)
  a, b = norm(a), norm(b)
  local result, place = 0, 1
  while a > 0 and b > 0 do
    local ra, rb = a % 2, b % 2
    if ra == 1 and rb == 1 then result = result + place end
    a, b = (a - ra) / 2, (b - rb) / 2
    place = place * 2
  end
  return result
end

local function band(a, b)
  if bitlib then return bitlib.band(a, b) end
  return bandFallback(a, b)
end

local function bxor(a, b)
  if bitlib then return bitlib.bxor(a, b) end
  a, b = norm(a), norm(b)
  return norm(a + b - 2 * bandFallback(a, b))
end

local function bnot(a)
  if bitlib then return bitlib.bnot(a) end
  return 4294967295 - norm(a)
end

local function lshift(a, n)
  if bitlib then return bitlib.lshift(a, n) end
  n = math.floor(n)
  if n <= 0 then return norm(a) end
  if n >= 32 then return 0 end
  return norm(norm(a) * (2 ^ n))
end

local function rshift(a, n)
  if bitlib then return bitlib.rshift(a, n) end
  n = math.floor(n)
  if n <= 0 then return norm(a) end
  if n >= 32 then return 0 end
  return math.floor(norm(a) / (2 ^ n))
end

local function rrotate(a, n)
  if bitlib then return bitlib.rrotate(a, n) end
  n = math.floor(n) % 32
  if n == 0 then return norm(a) end
  return norm(rshift(a, n) + lshift(a, 32 - n))
end

local function add(a, b)
  return norm(a + b)
end

local function add3(a, b, c)
  return norm(a + b + c)
end

local function add4(a, b, c, d)
  return norm(a + b + c + d)
end

local function add5(a, b, c, d, e)
  return norm(a + b + c + d + e)
end

local K = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5,
  0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
  0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
  0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
  0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
  0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function sha256_hex_fallback(message)
  local length = #message
  local bitLength = length * 8
  local padLength = (56 - (length + 1) % 64) % 64
  local high = math.floor(bitLength / MASK)
  local low = bitLength % MASK
  local lengthBytes = string.char(
    rshift(high, 24), band(rshift(high, 16), 0xff), band(rshift(high, 8), 0xff), band(high, 0xff),
    rshift(low, 24), band(rshift(low, 16), 0xff), band(rshift(low, 8), 0xff), band(low, 0xff)
  )
  local full = message .. "\128" .. string.rep("\0", padLength) .. lengthBytes

  local h0, h1, h2, h3 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
  local h4, h5, h6, h7 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
  local w = {}

  for chunk = 1, #full, 64 do
    for i = 0, 15 do
      local p = chunk + i * 4
      local b1, b2, b3, b4 = string.byte(full, p, p + 3)
      w[i + 1] = norm(lshift(b1, 24) + lshift(b2, 16) + lshift(b3, 8) + b4)
    end
    for i = 16, 63 do
      local w15 = w[i - 15 + 1]
      local s0 = bxor(bxor(rrotate(w15, 7), rrotate(w15, 18)), rshift(w15, 3))
      local w2 = w[i - 2 + 1]
      local s1 = bxor(bxor(rrotate(w2, 17), rrotate(w2, 19)), rshift(w2, 10))
      w[i + 1] = add4(w[i - 16 + 1], s0, w[i - 7 + 1], s1)
    end

    local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
    for i = 0, 63 do
      local s1 = bxor(bxor(rrotate(e, 6), rrotate(e, 11)), rrotate(e, 25))
      local ch = bxor(band(e, f), band(bnot(e), g))
      local temp1 = add5(h, s1, ch, K[i + 1], w[i + 1])
      local s0 = bxor(bxor(rrotate(a, 2), rrotate(a, 13)), rrotate(a, 22))
      local maj = bxor(bxor(band(a, b), band(a, c)), band(b, c))
      local temp2 = add(s0, maj)

      h = g
      g = f
      f = e
      e = add(d, temp1)
      d = c
      c = b
      b = a
      a = add(temp1, temp2)
    end

    h0 = add(h0, a)
    h1 = add(h1, b)
    h2 = add(h2, c)
    h3 = add(h3, d)
    h4 = add(h4, e)
    h5 = add(h5, f)
    h6 = add(h6, g)
    h7 = add(h7, h)
  end

  return string.format(
    "%08x%08x%08x%08x%08x%08x%08x%08x",
    h0, h1, h2, h3, h4, h5, h6, h7
  )
end

local fakeBand, fakeBxor, fakeBnot, fakeRrotate, fakeRshift, fakeLshift
if bitlib then
  fakeBand = bitlib.band
  fakeBxor = bitlib.bxor
  fakeBnot = bitlib.bnot
  fakeRrotate = bitlib.rrotate
  fakeRshift = bitlib.rshift
  fakeLshift = bitlib.lshift
end

local function sha256_hex_fast(message)
  local fastBand, fastBxor, fastBnot = fakeBand, fakeBxor, fakeBnot
  local fastRrotate, fastRshift, fastLshift = fakeRrotate, fakeRshift, fakeLshift
  local length = #message
  local bitLength = length * 8
  local padLength = (56 - (length + 1) % 64) % 64
  local high = math.floor(bitLength / MASK)
  local low = bitLength % MASK
  local lengthBytes = string.char(
    fastRshift(high, 24), fastBand(fastRshift(high, 16), 0xff),
    fastBand(fastRshift(high, 8), 0xff), fastBand(high, 0xff),
    fastRshift(low, 24), fastBand(fastRshift(low, 16), 0xff),
    fastBand(fastRshift(low, 8), 0xff), fastBand(low, 0xff)
  )
  local full = message .. "\128" .. string.rep("\0", padLength) .. lengthBytes

  local h0, h1, h2, h3 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
  local h4, h5, h6, h7 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
  local w = {}

  for chunk = 1, #full, 64 do
    for i = 0, 15 do
      local p = chunk + i * 4
      local b1, b2, b3, b4 = string.byte(full, p, p + 3)
      w[i + 1] = (fastLshift(b1, 24) + fastLshift(b2, 16) + fastLshift(b3, 8) + b4) % MASK
    end
    for i = 16, 63 do
      local w15 = w[i - 14]
      local s0 = fastBxor(fastRrotate(w15, 7), fastRrotate(w15, 18), fastRshift(w15, 3))
      local w2 = w[i - 1]
      local s1 = fastBxor(fastRrotate(w2, 17), fastRrotate(w2, 19), fastRshift(w2, 10))
      w[i + 1] = (w[i - 15] + s0 + w[i - 6] + s1) % MASK
    end

    local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
    for i = 0, 63 do
      local s1 = fastBxor(fastRrotate(e, 6), fastRrotate(e, 11), fastRrotate(e, 25))
      local ch = fastBxor(fastBand(e, f), fastBand(fastBnot(e), g))
      local temp1 = (h + s1 + ch + K[i + 1] + w[i + 1]) % MASK
      local s0 = fastBxor(fastRrotate(a, 2), fastRrotate(a, 13), fastRrotate(a, 22))
      local maj = fastBxor(fastBand(a, b), fastBand(a, c), fastBand(b, c))
      local temp2 = (s0 + maj) % MASK

      h = g
      g = f
      f = e
      e = (d + temp1) % MASK
      d = c
      c = b
      b = a
      a = (temp1 + temp2) % MASK
    end

    h0 = (h0 + a) % MASK
    h1 = (h1 + b) % MASK
    h2 = (h2 + c) % MASK
    h3 = (h3 + d) % MASK
    h4 = (h4 + e) % MASK
    h5 = (h5 + f) % MASK
    h6 = (h6 + g) % MASK
    h7 = (h7 + h) % MASK
  end

  return string.format(
    "%08x%08x%08x%08x%08x%08x%08x%08x",
    h0, h1, h2, h3, h4, h5, h6, h7
  )
end

local sha256_hex = bitlib and sha256_hex_fast or sha256_hex_fallback
return { hex = sha256_hex }

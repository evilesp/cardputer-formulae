-- arduino: the Arduino API on arch-esp, written in Lua on the API of the device, so an Arduino sketch translated to Lua keeps its
-- structure (setup and loop, Serial, Wire, SPI, pinMode ...):
--     local A = driver.load("arduino")
--     A.globals()                       -- puts pinMode, digitalWrite, Serial, Wire ... into the global table (A.globals(env): into env)
--     function setup() pinMode(LED_BUILTIN, OUTPUT) end
--     function loop() digitalWrite(LED_BUILTIN, HIGH) delay(500) digitalWrite(LED_BUILTIN, LOW) delay(500) end
--     A.run(setup, loop)                -- setup once, then loop until Ctrl+C or an error (a traceback is printed)
--
-- HOW TO REWRITE (Arduino C++ -> Lua)
--   int x = 5;  float y = 2.5;         ->  local x, y = 5, 2.5               (global variables of the sketch: plain Lua globals)
--   void setup() { ... }               ->  function setup() ... end
--   for (int i = 0; i < n; i++)        ->  for i = 0, n - 1 do ... end
--   if (a == b && !c) {...} else {...} ->  if a == b and not c then ... else ... end
--   x++ / x += 2 / x = a % b           ->  x = x + 1 / x = x + 2 / x = a % b   (integer division of ints: a // b; map() is C-like)
--   Serial.println(F("hi"));           ->  Serial.println("hi")              (F() is not needed)
--   Serial.print(x, HEX)               ->  Serial.print(x, HEX)
--   byte buf[4]; buf[0] = 1;           ->  local buf = {0, 0, 0, 0}; buf[1] = 1   (arrays begin at 1; pins and addresses stay as they are)
--   bitWrite(x, 3, 1);                 ->  x = bitWrite(x, 3, 1)              (Lua has no references: bitWrite, bitSet, bitClear return the value)
--   String s = "a" + b;                ->  local s = "a" .. b                  (also tostring(n), tonumber(s))
--   #include <Wire.h> / <SPI.h> / <WiFi.h> ->  Wire, SPI, WiFi are in the table of A (A.globals() makes them global)
--   delay(100) inside interrupts       ->  not needed: handlers run while the sketch is in delay() or between two loop() calls
-- Notes: analogRead is 12 bit (0..4095, 0..3.3 V); analogWrite is 8 bit (analogWriteResolution changes it); LED_BUILTIN is
-- the BOARD_LED pin of this board; A.config has the default pins: sda, scl (the touch/audio bus, 7 and 8), uart1 tx, rx and spi_cs.
--
-- The calls of the device that this layer is made of (the standard names, adc.read, pwm.setup, i2c.init, spi.init, uart.init,
-- timer.millis/delay ... are aliases of these and can replace them one day): gpio.mode/read/write (gpio.interrupt), gpio.adc
-- (adc.read, adc.readVoltage), gpio.pwm (pwm.setup/write/stop), gpio.tone/noTone, gpio.pulse, i2c.open (i2c.init), spi.open
-- (spi.init), uart.open (uart.init), sys.millis/micros/sleep/delayUs/yield (timer.*), sys.reboot (system.restart), sys.mem
-- (memory.heapInfo), key.poll (keyboard.read, Serial input), net.* and wifi.status (network), net.request (http).
-- gpio.watch(pin, "rising"|"falling"|"both", fn) is used for attachInterrupt when the firmware has it; without it the pin is
-- polled in delay(), delayMicroseconds() over 1 ms, yield() and between loop() calls.

local gpio, sys = gpio, sys

local A = {
  config = { sda = 7, scl = 8, uart1_tx = 37, uart1_rx = 38, spi_cs = nil },
}

A.HIGH, A.LOW = 1, 0
A.INPUT, A.OUTPUT, A.INPUT_PULLUP, A.INPUT_PULLDOWN = 0x01, 0x03, 0x05, 0x09
A.LED_BUILTIN = 26
A.RISING, A.FALLING, A.CHANGE = 1, 2, 3
A.LSBFIRST, A.MSBFIRST = 0, 1
A.DEC, A.HEX, A.OCT, A.BIN = 10, 16, 8, 2
A.PI, A.HALF_PI, A.TWO_PI, A.DEG_TO_RAD, A.RAD_TO_DEG = math.pi, math.pi / 2, math.pi * 2, math.pi / 180, 180 / math.pi
A.SPI_MODE0, A.SPI_MODE1, A.SPI_MODE2, A.SPI_MODE3 = 0, 1, 2, 3
A.SERIAL_8N1 = 0x800001c
A.WL_NO_SHIELD, A.WL_IDLE_STATUS, A.WL_NO_SSID_AVAIL, A.WL_CONNECTED, A.WL_CONNECT_FAILED, A.WL_DISCONNECTED = 255, 0, 1, 3, 4, 6
A.WIFI_STA, A.WIFI_AP, A.WIFI_OFF = 1, 2, 0
A.HTTP_CODE_OK = 200

local function toInt(v)
  if type(v) == "boolean" then return v and 1 or 0 end
  return math.tointeger(v) or math.floor(v)
end

---------------------------------------------------------------------------------------------------------------------------
-- background work: interrupts (polled), tone durations
---------------------------------------------------------------------------------------------------------------------------
local pollers = {}   -- pin -> { last, mode, fn }
local delayed = {}   -- { due, fn }
local inPoll = false

function A.poll()
  if inPoll then return end
  inPoll = true
  local ok, err = pcall(function()
    for pin, p in pairs(pollers) do
      local v = gpio.read(pin)
      local last = p.last
      p.last = v
      if v ~= last then
        local m = p.mode
        if m == 3 or (m == 1 and v == 1) or (m == 2 and v == 0) then p.fn() end
      end
    end
    local now = sys.millis()
    for i = #delayed, 1, -1 do
      local d = delayed[i]
      if d and now >= d.due then
        table.remove(delayed, i)
        d.fn()
      end
    end
  end)
  inPoll = false
  if not ok then error(err, 0) end
end

local function hasWork()
  return next(pollers) ~= nil or #delayed > 0
end

function A.digitalPinToInterrupt(pin) return pin end
local watches = {}
function A.attachInterrupt(pin, fn, mode)
  A.detachInterrupt(pin)
  if type(gpio.watch) == "function" then
    local edge = mode == 3 and "both" or mode == 1 and "rising" or "falling"
    local ok, h = pcall(gpio.watch, pin, edge, fn)
    if ok and h then watches[pin] = h; return end
  end
  pollers[pin] = { last = gpio.read(pin), mode = mode, fn = fn }
end
function A.detachInterrupt(pin)
  pollers[pin] = nil
  local h = watches[pin]
  if h and h.stop then pcall(h.stop, h) end
  watches[pin] = nil
end
function A.noInterrupts() end
function A.interrupts() end

---------------------------------------------------------------------------------------------------------------------------
-- time
---------------------------------------------------------------------------------------------------------------------------
function A.millis() return sys.millis() & 0xffffffff end
function A.micros() return (sys.micros and sys.micros() or sys.millis() * 1000) & 0xffffffff end
function A.delay(ms)
  ms = toInt(ms)
  local deadline = sys.millis() + ms
  repeat
    A.poll()
    local left = deadline - sys.millis()
    if left <= 0 then break end
    local step = left
    if next(pollers) then step = math.min(step, 1) end
    for _, d in ipairs(delayed) do step = math.min(step, math.max(d.due - sys.millis(), 1)) end
    sys.sleep(step)
  until false
end
function A.delayMicroseconds(us)
  us = toInt(us)
  if us >= 1000 then A.delay(us // 1000) elseif us > 0 and sys.delayUs then sys.delayUs(us) end
end
function A.yield()
  A.poll()
  if sys.yield then sys.yield() end
end

---------------------------------------------------------------------------------------------------------------------------
-- pins
---------------------------------------------------------------------------------------------------------------------------
function A.pinMode(pin, mode)
  if mode == A.OUTPUT then gpio.mode(pin, "out")
  elseif mode == A.INPUT_PULLUP then gpio.mode(pin, "pullup")
  elseif mode == A.INPUT_PULLDOWN then gpio.mode(pin, "pulldown")
  else gpio.mode(pin, "in") end
end
function A.digitalWrite(pin, v) gpio.write(pin, (v ~= 0 and v ~= false) and 1 or 0) end
function A.digitalRead(pin) return gpio.read(pin) end

local adcBits, pwmBits = 12, 8
function A.analogReadResolution(bits) adcBits = bits end
function A.analogWriteResolution(bits) pwmBits = bits end
function A.analogReadMilliVolts(pin) return gpio.adc(pin) end
function A.analogRead(pin)
  local max = (1 << adcBits) - 1
  return math.min(max, gpio.adc(pin) * max // 3300)
end

local pwmFreq = {}   -- pin -> frequency
local channels = {}  -- legacy ledcSetup: channel -> { freq, bits, pin }
function A.analogWriteFrequency(pin, hz) pwmFreq[pin] = hz end
function A.analogWrite(pin, v)
  local max = (1 << pwmBits) - 1
  v = math.max(0, math.min(max, toInt(v)))
  gpio.pwm(pin, pwmFreq[pin] or 1000, v / max)
end
-- core 3.x: ledcAttach(pin, freq, resolution) / ledcWrite(pin, duty); core 2.x: ledcSetup(channel, freq, res), ledcAttachPin(pin, channel), ledcWrite(channel, duty)
local ledc = {}      -- pin -> { freq, bits }
function A.ledcAttach(pin, freq, bits) ledc[pin] = { freq = freq, bits = bits or 8 }; return true end
function A.ledcSetup(ch, freq, bits) channels[ch] = { freq = freq, bits = bits or 8 }; return freq end
function A.ledcAttachPin(pin, ch)
  local c = channels[ch]
  if not c then error("ledcAttachPin: call ledcSetup(" .. tostring(ch) .. ", freq, resolution) first", 2) end
  c.pin = pin
  ledc[pin] = c
end
function A.ledcWrite(x, duty)
  local cfg = ledc[x]
  local pin = x
  if not cfg and channels[x] and channels[x].pin then cfg, pin = channels[x], channels[x].pin end
  if not cfg then error("ledcWrite: pin or channel " .. tostring(x) .. " is not attached", 2) end
  local max = (1 << cfg.bits) - 1
  gpio.pwm(pin, cfg.freq, math.max(0, math.min(max, toInt(duty))) / max)
end
function A.ledcDetach(pin) ledc[pin] = nil; gpio.pwm(pin) end
function A.ledcDetachPin(pin) A.ledcDetach(pin) end
function A.ledcWriteTone(pin, hz) if hz > 0 then gpio.tone(pin, toInt(hz)) else gpio.noTone(pin) end return hz end

function A.tone(pin, hz, duration)
  gpio.tone(pin, toInt(hz))
  for i = #delayed, 1, -1 do if delayed[i].pin == pin then table.remove(delayed, i) end end
  if duration and duration > 0 then
    delayed[#delayed + 1] = { due = sys.millis() + duration, pin = pin, fn = function() gpio.noTone(pin) end }
  end
end
function A.noTone(pin)
  for i = #delayed, 1, -1 do if delayed[i].pin == pin then table.remove(delayed, i) end end
  gpio.noTone(pin)
end
function A.pulseIn(pin, state, timeout) return gpio.pulse(pin, state, timeout or 1000000) end
function A.shiftOut(data, clock, order, value)
  for i = 0, 7 do
    local bit = order == A.LSBFIRST and (value >> i) & 1 or (value >> (7 - i)) & 1
    gpio.write(data, bit)
    gpio.write(clock, 1)
    gpio.write(clock, 0)
  end
end
function A.shiftIn(data, clock, order)
  local v = 0
  for i = 0, 7 do
    gpio.write(clock, 1)
    local bit = gpio.read(data)
    gpio.write(clock, 0)
    if order == A.LSBFIRST then v = v | (bit << i) else v = v | (bit << (7 - i)) end
  end
  return v
end

---------------------------------------------------------------------------------------------------------------------------
-- math and bits
---------------------------------------------------------------------------------------------------------------------------
local function truncdiv(a, b)
  local q = a // b
  if q < 0 and q * b ~= a then q = q + 1 end
  return q
end
function A.map(x, inMin, inMax, outMin, outMax)
  if math.type(x) == "integer" and math.type(inMin) == "integer" and math.type(inMax) == "integer"
     and math.type(outMin) == "integer" and math.type(outMax) == "integer" then
    return truncdiv((x - inMin) * (outMax - outMin), inMax - inMin) + outMin   -- C integer arithmetic, as Arduino
  end
  return (x - inMin) * (outMax - outMin) / (inMax - inMin) + outMin
end
function A.constrain(x, lo, hi) if x < lo then return lo elseif x > hi then return hi end return x end
A.min, A.max, A.abs = math.min, math.max, math.abs
function A.sq(x) return x * x end
A.sqrt, A.pow, A.sin, A.cos, A.tan = math.sqrt, function(a, b) return a ^ b end, math.sin, math.cos, math.tan
A.radians = math.rad
A.degrees = math.deg
-- random(max) is 0..max-1, random(min, max) is min..max-1
function A.random(a, b)
  if b == nil then return math.random(0, a - 1) end
  return math.random(a, b - 1)
end
function A.randomSeed(s) math.randomseed(toInt(s)) end
function A.bitRead(v, n) return (v >> n) & 1 end
function A.bitSet(v, n) return v | (1 << n) end
function A.bitClear(v, n) return v & ~(1 << n) end
function A.bitWrite(v, n, b) if b ~= 0 and b ~= false then return v | (1 << n) end return v & ~(1 << n) end
function A.bit(n) return 1 << n end
function A.lowByte(v) return v & 0xff end
function A.highByte(v) return (v >> 8) & 0xff end
function A.isDigit(c) return type(c) == "string" and c:match("^%d$") ~= nil end
function A.isAlpha(c) return type(c) == "string" and c:match("^%a$") ~= nil end
function A.isSpace(c) return type(c) == "string" and c:match("^%s$") ~= nil end
function A.isUpperCase(c) return type(c) == "string" and c:match("^%u$") ~= nil end
function A.isLowerCase(c) return type(c) == "string" and c:match("^%l$") ~= nil end
function A.isAlphaNumeric(c) return type(c) == "string" and c:match("^%w$") ~= nil end
function A.esp_random() return math.random(0, 0xffffffff) end

---------------------------------------------------------------------------------------------------------------------------
-- Serial: Serial is the terminal (the keyboard in, the screen out); Serial1 and Serial2 are UART ports
---------------------------------------------------------------------------------------------------------------------------
local function out(s)
  if io and io.write then io.write(s) elseif term and term.write then term.write(s) else print(s) end
end

local function formatNumber(v, arg)
  if type(v) == "number" then
    if math.type(v) == "integer" then
      if arg == 16 then return string.format("%X", v) end
      if arg == 8 then return string.format("%o", v) end
      if arg == 2 then
        if v == 0 then return "0" end
        local s, n = "", v & 0xffffffff
        while n > 0 do s = (n & 1) .. s; n = n >> 1 end
        return s
      end
      return tostring(v)
    end
    return string.format("%." .. (arg and arg < 10 and arg or 2) .. "f", v)
  end
  return tostring(v)
end

local function makeSerial(read, write, avail, close)
  local S = {}
  local rxbuf = ""
  local timeout = 1000
  local function fill()
    if read then rxbuf = rxbuf .. (read() or "") end
  end
  function S.begin(baud, ...) if S._begin then S._begin(baud, ...) end end
  S["end"] = function() if close then close() end end
  function S.setTimeout(ms) timeout = ms end
  function S.available() fill(); return #rxbuf end
  function S.availableForWrite() return 128 end
  function S.peek() fill(); if rxbuf == "" then return -1 end return rxbuf:byte(1) end
  function S.read() fill(); if rxbuf == "" then return -1 end local b = rxbuf:byte(1); rxbuf = rxbuf:sub(2); return b end
  function S.readString() fill(); local s = rxbuf; rxbuf = ""; return s end
  function S.readStringUntil(c)
    local deadline = sys.millis() + timeout
    repeat
      fill()
      local i = rxbuf:find(c, 1, true)
      if i then local s = rxbuf:sub(1, i - 1); rxbuf = rxbuf:sub(i + 1); return s end
      if sys.millis() >= deadline then break end
      A.delay(1)
    until false
    local s = rxbuf
    rxbuf = ""
    return s
  end
  function S.parseInt()
    fill()
    local num = rxbuf:match("^%s*(-?%d+)")
    if num then rxbuf = rxbuf:gsub("^%s*-?%d+", "", 1) return tonumber(num) end
    return 0
  end
  function S.find(text) fill(); local i, j = rxbuf:find(text, 1, true); if i then rxbuf = rxbuf:sub(j + 1) return true end return false end
  function S.flush() end
  function S.print(v, arg) write(formatNumber(v, arg)) end
  function S.println(v, arg) write((v == nil and "" or formatNumber(v, arg)) .. "\n") end
  function S.printf(f, ...) write(string.format(f, ...)) end
  function S.write(v, n)
    if type(v) == "number" then write(string.char(v & 255)) return 1 end
    if type(v) == "table" then local s = {}; for i = 1, n or #v do s[i] = string.char(v[i] & 255) end; write(table.concat(s)) return #s end
    write(tostring(v)); return #tostring(v)
  end
  return S
end

local keyNames = { enter = "\n", space = " ", tab = "\t", backspace = "\b" }
A.Serial = makeSerial(function()
  if not key or not key.poll then return nil end
  local k = key.poll()
  if not k then return nil end
  if keyNames[k] then return keyNames[k] end
  if #k == 1 then return k end
  return nil
end, out)

local function uartSerial(defaults)
  local port
  local S
  S = makeSerial(function()
    if not port then return nil end
    local n = port:available()
    if n and n > 0 then return port:read(n) end
  end, function(s) if port then port:write(s) end end, nil, function() if port then port:close(); port = nil end end)
  -- begin(baud, config, rxPin, txPin)
  S._begin = function(baud, config, rx, tx)
    local p, err = uart.open({ rx = rx or defaults.rx, tx = tx or defaults.tx, baud = baud or 9600 })
    if not p then error("Serial: " .. tostring(err), 3) end
    port = p
  end
  return S
end
A.Serial1 = uartSerial({ rx = A.config.uart1_rx, tx = A.config.uart1_tx })
A.Serial2 = uartSerial({})

---------------------------------------------------------------------------------------------------------------------------
-- Wire (I2C)
---------------------------------------------------------------------------------------------------------------------------
local function makeWire()
  local W = { _bus = nil, _addr = nil, _tx = {}, _rx = "", _pending = nil, _clock = 100000 }
  function W.begin(sda, scl, freq)
    if W._bus then return true end
    local bus, err = i2c.open({ sda = sda or A.config.sda, scl = scl or A.config.scl, clock = freq or W._clock })
    if not bus then error("Wire.begin: " .. tostring(err), 2) end
    W._bus = bus
    return true
  end
  function W.setClock(hz) W._clock = hz end
  function W.setPins() end
  W["end"] = function() if W._bus and W._bus.close then W._bus:close() end W._bus = nil end
  function W.beginTransmission(addr) W._addr = addr; W._tx = {} end
  function W.write(v, n)
    if type(v) == "number" then W._tx[#W._tx + 1] = string.char(v & 255) return 1 end
    if type(v) == "table" then for i = 1, n or #v do W._tx[#W._tx + 1] = string.char(v[i] & 255) end return n or #v end
    W._tx[#W._tx + 1] = tostring(v)
    return #tostring(v)
  end
  -- endTransmission(stop = true) -> 0 success, 2 address NACK, 4 other error. With stop false the bytes wait for requestFrom (a register read).
  function W.endTransmission(stop)
    if not W._bus then error("Wire: call Wire.begin() first", 2) end
    local data = table.concat(W._tx)
    if stop == false or stop == 0 then
      W._pending = { addr = W._addr, data = data }
      return 0
    end
    if data == "" then   -- the scan of the sketches: does the address answer?
      for _, a in ipairs(W._bus:scan()) do if a == W._addr then return 0 end end
      return 2
    end
    local ok = W._bus:write(W._addr, data)
    return ok and 0 or 2
  end
  function W.requestFrom(addr, qty, stop)
    if not W._bus then error("Wire: call Wire.begin() first", 2) end
    local d
    local p = W._pending
    W._pending = nil
    if p and p.addr == addr and p.data ~= "" then d = W._bus:writeRead(addr, p.data, qty)
    else d = W._bus:read(addr, qty) end
    W._rx = d or ""
    return #W._rx
  end
  function W.available() return #W._rx end
  function W.read() if W._rx == "" then return -1 end local b = W._rx:byte(1); W._rx = W._rx:sub(2); return b end
  function W.peek() if W._rx == "" then return -1 end return W._rx:byte(1) end
  function W.scan()   -- not Arduino's, a help for sketches that scan: the list of addresses
    W.begin()
    return W._bus:scan()
  end
  return W
end
A.Wire = makeWire()
A.Wire1 = makeWire()

---------------------------------------------------------------------------------------------------------------------------
-- SPI: the device drives a chip select pin of its own around a transfer (spi.open needs one); set A.config.spi_cs or pass ss to
-- SPI.begin(sck, miso, mosi, ss); otherwise an unused pin of gpio.pins() is taken
---------------------------------------------------------------------------------------------------------------------------
function A.SPISettings(clock, bitOrder, mode) return { clock = clock or 1000000, order = bitOrder or A.MSBFIRST, mode = mode or 0 } end
local function reverse8(b)
  local r = 0
  for i = 0, 7 do r = r | (((b >> i) & 1) << (7 - i)) end
  return r
end
local function makeSPI()
  local S = { _pins = {}, _set = A.SPISettings(), _bus = nil, _openKey = nil }
  function S.begin(sck, miso, mosi, ss)
    S._pins = { sck = sck, miso = miso, mosi = mosi, ss = ss }
    S._bus = nil
  end
  local function open()
    local p, set = S._pins, S._set
    if not p.sck or not p.mosi then error("SPI.begin(sck, miso, mosi, ss) needs the pins on this device", 3) end
    local key = table.concat({ set.clock, set.mode }, ",")
    if S._bus and S._openKey == key then return S._bus end
    if S._bus and S._bus.close then S._bus:close() end
    local cs = p.ss or A.config.spi_cs
    if not cs then
      local pins = gpio.pins and gpio.pins() or {}
      for i = #pins, 1, -1 do
        if pins[i] ~= p.sck and pins[i] ~= p.mosi and pins[i] ~= p.miso then cs = pins[i]; break end
      end
    end
    local bus, err = spi.open({ sck = p.sck, mosi = p.mosi, miso = p.miso, cs = cs, mode = set.mode, clock = set.clock })
    if not bus then error("SPI: " .. tostring(err), 3) end
    S._bus, S._openKey = bus, key
    return bus
  end
  function S.beginTransaction(settings) S._set = settings or A.SPISettings() end
  function S.endTransaction() end
  function S.setBitOrder(o) S._set.order = o end
  function S.setDataMode(m) S._set.mode = m end
  function S.setClockDivider(d) S._set.clock = 80000000 // d end
  function S.setFrequency(hz) S._set.clock = hz end
  S["end"] = function() if S._bus and S._bus.close then S._bus:close() end S._bus = nil end
  local function xfer(s)
    if S._set.order == A.LSBFIRST then
      s = s:gsub(".", function(c) return string.char(reverse8(c:byte())) end)
    end
    local back = open():transfer(s)
    if not back then error("SPI: transfer failed", 3) end
    if S._set.order == A.LSBFIRST then
      back = back:gsub(".", function(c) return string.char(reverse8(c:byte())) end)
    end
    return back
  end
  -- transfer(byte) -> byte; transfer(string) -> string; transfer(table, n): the table is filled with the answer
  function S.transfer(v, n)
    if type(v) == "number" then return xfer(string.char(v & 255)):byte() end
    if type(v) == "string" then return xfer(v) end
    local s = {}
    for i = 1, n or #v do s[i] = string.char(v[i] & 255) end
    local back = xfer(table.concat(s))
    for i = 1, #back do v[i] = back:byte(i) end
    return v
  end
  function S.transfer16(v)
    local b = xfer(string.char((v >> 8) & 255, v & 255))
    return (b:byte(1) << 8) | b:byte(2)
  end
  function S.write(v, n) S.transfer(v, n) end
  function S.write16(v) S.transfer16(v) end
  return S
end
A.SPI = makeSPI()
A.HSPI = makeSPI()
A.VSPI = A.SPI

---------------------------------------------------------------------------------------------------------------------------
-- WiFi and HTTPClient
---------------------------------------------------------------------------------------------------------------------------
local scanned = {}
local W = { _fail = false }
function W.mode() end
function W.setAutoReconnect() end
function W.persistent() end
function W.setHostname() end
function W.begin(ssid, pass)
  if not ssid and net.saved then ssid = net.saved() end
  local ok = net.connect(ssid, pass or "")
  W._fail = not ok
  return W.status()
end
function W.disconnect() net.disconnect() end
function W.isConnected() return net.connected() and true or false end
function W.status()
  if net.connected() then return A.WL_CONNECTED end
  return W._fail and A.WL_CONNECT_FAILED or A.WL_DISCONNECTED
end
function W.localIP() return net.ip() end
function W.SSID(i)
  if i ~= nil then return scanned[i + 1] and scanned[i + 1].ssid or "" end
  return net.ssid()
end
function W.RSSI(i)
  if i ~= nil then return scanned[i + 1] and scanned[i + 1].rssi or 0 end
  return wifi and wifi.status and (wifi.status() or {}).rssi or 0
end
function W.macAddress() return wifi and wifi.status and (wifi.status() or {}).mac or "00:00:00:00:00:00" end
function W.gatewayIP() return wifi and wifi.status and (wifi.status() or {}).gateway or "0.0.0.0" end
function W.scanNetworks()
  scanned = net.scan() or {}
  return #scanned
end
function W.encryptionType(i) local a = scanned[i + 1]; return (a and a.open) and 0 or 3 end
function W.channel(i) local a = scanned[i + 1]; return a and a.channel or 0 end
A.WiFi = W

local H = {}
function H.begin(url) H._url = url; H._headers = {}; H._body = nil end
function H.addHeader(k, v) H._headers[k] = v end
function H.setTimeout() end
function H.end_() end
H["end"] = function() end
local function http(method, payload)
  local status, body = net.request({ url = H._url, method = method, headers = H._headers, body = payload })
  if not status then H._body = ""; return -1 end
  H._body = body
  return status
end
function H.GET() return http("GET") end
function H.POST(payload) return http("POST", payload or "") end
function H.PUT(payload) return http("PUT", payload or "") end
function H.getString() return H._body or "" end
function H.getSize() return #(H._body or "") end
function H.errorToString(code) return code < 0 and "connection failed" or "" end
A.HTTPClient = function() return H end

---------------------------------------------------------------------------------------------------------------------------
-- ESP and the runner
---------------------------------------------------------------------------------------------------------------------------
A.ESP = {
  restart = function() if sys.reboot then sys.reboot() end end,
  getFreeHeap = function() local m = sys.mem and sys.mem(); return m and m.free or 0 end,
  getFreePsram = function() local m = sys.mem and sys.mem(); return m and m.psramFree or 0 end,
  getChipModel = function() return "ESP32-P4" end,
  getCpuFreqMHz = function() return 360 end,
}

-- run(setup, loop [, {loops = N}]): setup() once, then loop() again and again (until Ctrl+C, or N times for a test)
function A.run(setup, loop, opts)
  opts = opts or {}
  local ok, err = xpcall(function()
    if setup then setup() end
    local n = 0
    while not opts.loops or n < opts.loops do
      if loop then loop() end
      n = n + 1
      A.yield()
      if not hasWork() and sys.yield == nil then sys.sleep(1) end
    end
  end, function(e) return debug and debug.traceback and debug.traceback(tostring(e), 2) or e end)
  if not ok then print(err) end
  return ok
end

-- globals([env]): every name above into env (the global table by default), so a sketch can use pinMode(...) as it is
function A.globals(env)
  env = env or _G
  for k, v in pairs(A) do
    if k ~= "config" and k ~= "run" and k ~= "globals" and k ~= "poll" then env[k] = v end
  end
  env.HTTPClient = A.HTTPClient
  env.String = tostring
  return env
end

return A

-- upy: MicroPython on arch-esp. A layer of the modules machine, utime (time), network, ujson, urequests, usocket, ubinascii,
-- uhashlib, ustruct and uos, written in Lua on the API of the device, so a MicroPython project translated to Lua keeps its
-- code almost as it was:
--     local upy = driver.load("upy")
--     local machine, utime, network = upy.machine, upy.utime, upy.network
--     local Pin = machine.Pin
--
-- HOW TO REWRITE (MicroPython -> Lua)
--   from machine import Pin, PWM       ->  local upy = driver.load("upy"); local Pin, PWM = upy.machine.Pin, upy.machine.PWM
--   import utime / import time         ->  local utime = upy.utime            (also upy.time, the same table)
--   import network, ujson, urequests   ->  local network, ujson, urequests = upy.network, upy.ujson, upy.urequests
--   led = Pin(2, Pin.OUT)              ->  local led = Pin(2, Pin.OUT)        (Pin(...) is called, not Pin:new)
--   led.value(1) / led.on() / led()    ->  led.value(1) / led.on() / led(1)   (methods are called with a dot, as in Python)
--   x = tuple[0]                       ->  x = tuple[1]                       (Lua lists begin at 1; returned tuples are tables)
--   try: ... except OSError as e:      ->  local ok, e = pcall(function() ... end)   (errors are error() with "OSError: ...")
--   while True: ...                    ->  while true do ... end
--   utime.sleep_ms(100)                ->  utime.sleep_ms(100)                (sleeping also runs timers and pin irq handlers)
--   bytes / bytearray                  ->  Lua strings for data given to a call; for "...into" buffers a table of integers,
--                                          filled in place (buf = {} ; i2c.readfrom_into(0x68, buf)), see upy.bytearray(n)
--   b"\x01\x02"                        ->  "\x01\x02"
--   print("a", 1)                      ->  print("a", 1)
-- Indexes begin at 0 only where the hardware has them (pin numbers, bus ids): list positions are Lua's, from 1.
--
-- The calls on the device that this layer is made of (the standard names, adc.read, pwm.setup, i2c.init ..., are aliases
-- of these and can replace them one day): gpio.mode/read/write (gpio.interrupt), gpio.adc (adc.read, adc.readVoltage),
-- gpio.pwm (pwm.setup/write/stop), gpio.pulse, i2c.open (i2c.init), spi.open (spi.init), uart.open (uart.init), sys.millis/
-- micros/sleep/delayUs (timer.millis/micros/delay), sys.reboot/deepSleep (system.restart), net.* and wifi.status (network),
-- net.request (http), socket.tcp (network TCP), os.time (rtc.getTime), fs.* (fs), sys.mem (memory.heapInfo).
-- gpio.watch(pin, "rising"|"falling"|"both", fn) is used for Pin.irq when the firmware has it; without it a pin is polled
-- while the program sleeps or calls upy.poll(). Timer is cooperative the same way: its callback runs in sleep_ms, sleep, idle
-- and poll, not inside a running loop that never sleeps.

local gpio, sys = gpio, sys

local upy = { config = {} }

local function oserr(code, name, detail)
  error("OSError: [Errno " .. code .. "] " .. name .. (detail and (" " .. detail) or ""), 3)
end

local function pinnum(p)
  if type(p) == "table" and p._id then return p._id end
  if type(p) == "number" then return math.tointeger(p) or p end
  error("a pin is a number or a machine.Pin, not " .. type(p), 3)
end

-- keyword arguments: a table as an argument is read as {name = value}; a plain value stays positional
local function kwargs(list, ...)
  local out = {}
  local n = select("#", ...)
  local last = n > 0 and select(n, ...) or nil
  local args = { ... }
  if type(last) == "table" and not last._id and not last[1] then
    for k, v in pairs(last) do out[k] = v end
    n = n - 1
  end
  for i = 1, math.min(n, #list) do
    if args[i] ~= nil then out[list[i]] = args[i] end
  end
  return out
end

function upy.bytearray(n, fill)
  local t = {}
  for i = 1, n do t[i] = fill or 0 end
  return t
end

local function fillInto(buf, s)
  for i = 1, #s do buf[i] = s:byte(i) end
  return s
end

local function toStr(data)
  if type(data) == "string" then return data end
  if type(data) == "table" then
    local p = {}
    for i = 1, #data do p[i] = string.char(data[i] & 255) end
    return table.concat(p)
  end
  if type(data) == "number" then return string.char(data & 255) end
  error("bytes expected", 3)
end
upy.tostr = toStr

---------------------------------------------------------------------------------------------------------------------------
-- scheduler: timers and pin irq handlers that run while the program sleeps
---------------------------------------------------------------------------------------------------------------------------
local timers = {}   -- active Timer objects
local pollers = {}  -- Pin objects with a polled irq handler
local inPoll = false

local function nowMs() return sys.millis() end

function upy.poll()
  if inPoll then return end
  inPoll = true
  local ok, err = pcall(function()
    for _, p in ipairs(pollers) do p._check() end
    local now = nowMs()
    for i = #timers, 1, -1 do
      local t = timers[i]
      if t and t._due and now >= t._due then
        if t._mode == 1 then
          t._due = t._due + t._period
          if t._due <= now then t._due = now + t._period end
        else
          t._due = nil
          for j = #timers, 1, -1 do if timers[j] == t then table.remove(timers, j) end end
        end
        t._cb(t)
      end
    end
  end)
  inPoll = false
  if not ok then error(err, 0) end
end

local function nextDue(now)
  local d
  for _, t in ipairs(timers) do
    if t._due and (not d or t._due < d) then d = t._due end
  end
  return d and math.max(d - now, 0)
end

local function sleepMs(ms)
  local deadline = nowMs() + ms
  repeat
    upy.poll()
    local now = nowMs()
    local left = deadline - now
    if left <= 0 then break end
    local step = left
    if #pollers > 0 then step = math.min(step, 1) end
    local due = nextDue(now)
    if due then step = math.min(step, math.max(due, 1)) end
    sys.sleep(step)
  until false
end
upy.sleep_ms = sleepMs

---------------------------------------------------------------------------------------------------------------------------
-- machine
---------------------------------------------------------------------------------------------------------------------------
local machine = {}
upy.machine = machine


-- Methods of the classes below work with a dot, as translated Python (adc.read_u16()), and with a colon (adc:read_u16()):
-- the object is passed as self either way.
local function bound(M)
  return function(t, k)
    local f = M[k]
    if type(f) ~= "function" then return f end
    local b = function(a, ...)
      if a == t then return f(t, ...) end
      return f(t, a, ...)
    end
    rawset(t, k, b)
    return b
  end
end

-- Pin ---------------------------------------------------------------------------------------------------------------------
local Pin = { IN = 0, OUT = 1, OPEN_DRAIN = 2, ALT = 3, PULL_UP = 1, PULL_DOWN = 2, IRQ_RISING = 1, IRQ_FALLING = 2 }
local pinCache = {}

local function pinMeta()
  local M = {}
  M.__index = function(self, k) return M[k] end
  M.__call = function(self, v)
    if v == nil then return self.value() end
    return self.value(v)
  end
  M.__tostring = function(self)
    local modes = { [0] = "IN", "OUT", "OPEN_DRAIN", "ALT" }
    return "Pin(" .. self._id .. ", mode=" .. (modes[self._mode] or "?") .. ")"
  end
  return M
end
local PinMeta = pinMeta()

local function applyMode(p)
  local m = p._mode
  if m == Pin.OUT or m == Pin.OPEN_DRAIN then
    gpio.mode(p._id, "out")
  elseif m == Pin.IN then
    gpio.mode(p._id, p._pull == Pin.PULL_UP and "pullup" or p._pull == Pin.PULL_DOWN and "pulldown" or "in")
  end
end

local function pinInit(p, mode, pull, value)
  if mode ~= nil and mode ~= -1 then p._mode = mode end
  if pull ~= nil and pull ~= -1 then p._pull = pull end
  if p._mode ~= nil then applyMode(p) end
  if value ~= nil and (p._mode == Pin.OUT or p._mode == Pin.OPEN_DRAIN) then
    p._out = value ~= 0 and value ~= false and 1 or 0
    gpio.write(p._id, p._out)
  end
end

-- Pin(id, mode, pull, value)   or   Pin(id, {mode=, pull=, value=})
setmetatable(Pin, {
  __call = function(_, id, ...)
    local o = kwargs({ "mode", "pull", "value" }, ...)
    id = pinnum(id)
    local p = pinCache[id]
    if not p then
      p = setmetatable({ _id = id, _out = 0 }, PinMeta)
      local function level()
        local ok, v = pcall(gpio.read, id)
        return ok and v or 0
      end
      function p.value(v)
        if v == nil then
          if p._mode == Pin.OUT then return p._out end
          return level()
        end
        p._out = (v ~= 0 and v ~= false) and 1 or 0
        if p._mode == nil then p._mode = Pin.OUT; applyMode(p) end
        gpio.write(id, p._out)
      end
      function p.on() p.value(1) end
      function p.off() p.value(0) end
      function p.toggle() p.value(p._out == 0 and 1 or 0) end
      function p.init(...)
        local a = kwargs({ "mode", "pull", "value" }, ...)
        pinInit(p, a.mode, a.pull, a.value)
      end
      function p.mode() return p._mode end
      function p.pull() return p._pull end
      function p.drive() return 0 end
      p._last = nil
      function p._check()
        local v = level()
        local last = p._last
        p._last = v
        if last ~= nil and v ~= last and p._handler then
          local trig = p._trigger
          if (v == 1 and trig & 1 ~= 0) or (v == 0 and trig & 2 ~= 0) then p._handler(p) end
        end
      end
      -- irq(handler=None, trigger=IRQ_FALLING | IRQ_RISING)
      function p.irq(...)
        local a = kwargs({ "handler", "trigger" }, ...)
        for i = #pollers, 1, -1 do if pollers[i] == p then table.remove(pollers, i) end end
        if p._watch and p._watch.stop then pcall(p._watch.stop, p._watch) end
        p._watch = nil
        p._handler = a.handler
        p._trigger = a.trigger or 3
        if not a.handler then return p end
        local edge = p._trigger == 3 and "both" or p._trigger == 1 and "rising" or "falling"
        if type(gpio.watch) == "function" then
          local ok, h = pcall(gpio.watch, id, edge, function() a.handler(p) end)
          if ok and h then p._watch = h; return p end
        end
        p._last = level()
        pollers[#pollers + 1] = p
        return p
      end
      pinCache[id] = p
    end
    pinInit(p, o.mode, o.pull, o.value)
    return p
  end,
})
machine.Pin = Pin

-- PWM ---------------------------------------------------------------------------------------------------------------------
-- PWM(pin, freq=5000, duty_u16=0, duty_ns=None): gpio.pwm(pin, freq, duty 0..1); the duty counts at 10 bits on the device
local PWM = {}
local PWMMeta = {}
PWMMeta.__index = bound(PWMMeta)
setmetatable(PWM, { __call = function(_, pin, ...)
  local o = kwargs({ "freq", "duty", "duty_u16", "duty_ns" }, ...)
  local self = setmetatable({ _pin = pinnum(pin), _freq = 5000, _duty = 0, _on = false }, PWMMeta)
  self:init(o)
  return self
end })
function PWMMeta._apply(self)
  if self._on then gpio.pwm(self._pin, self._freq, self._duty / 65535) end
end
function PWMMeta.init(self, ...)
  local o = kwargs({ "freq", "duty", "duty_u16", "duty_ns" }, ...)
  if o.freq then self._freq = math.tointeger(o.freq) or math.floor(o.freq) end
  if o.duty_u16 then self._duty = o.duty_u16 end
  if o.duty then self._duty = o.duty * 64 end   -- legacy 0..1023
  if o.duty_ns then self._duty = math.min(65535, o.duty_ns * self._freq * 65535 // 1000000000) end
  self._on = true
  self:_apply()
end
function PWMMeta.freq(self, f)
  if f == nil then return self._freq end
  self._freq = math.tointeger(f) or math.floor(f)
  self:_apply()
end
function PWMMeta.duty_u16(self, d)
  if d == nil then return self._duty end
  self._duty = math.max(0, math.min(65535, d))
  self._on = true
  self:_apply()
end
function PWMMeta.duty(self, d)
  if d == nil then return self._duty // 64 end
  self:duty_u16(d * 64)
end
function PWMMeta.duty_ns(self, ns)
  if ns == nil then return self._duty * 1000000000 // (self._freq * 65535) end
  self:duty_u16(math.min(65535, ns * self._freq * 65535 // 1000000000))
end
function PWMMeta.deinit(self)
  self._on = false
  gpio.pwm(self._pin)
end
machine.PWM = PWM

-- ADC ---------------------------------------------------------------------------------------------------------------------
local ADC = { ATTN_0DB = 0, ATTN_2_5DB = 1, ATTN_6DB = 2, ATTN_11DB = 3, WIDTH_9BIT = 9, WIDTH_10BIT = 10, WIDTH_11BIT = 11,
              WIDTH_12BIT = 12 }
local ADCMeta = {}
ADCMeta.__index = bound(ADCMeta)
setmetatable(ADC, { __call = function(_, pin)
  return setmetatable({ _pin = pinnum(pin), _width = 12 }, ADCMeta)
end })
function ADCMeta.read_uv(self) return gpio.adc(self._pin) * 1000 end
function ADCMeta.read_u16(self) return math.min(65535, gpio.adc(self._pin) * 65535 // 3300) end
function ADCMeta.read(self) return math.min(4095, gpio.adc(self._pin) * 4095 // 3300) end   -- legacy, 12 bits
function ADCMeta.atten(self, a) end
function ADCMeta.width(self, w) self._width = w end
machine.ADC = ADC

-- I2C ---------------------------------------------------------------------------------------------------------------------
-- I2C(id, scl, sda, freq): a table {scl=, sda=, freq=} instead of the positional values works too
local I2C = {}
local I2CMeta = {}
I2CMeta.__index = bound(I2CMeta)
setmetatable(I2C, { __call = function(_, id, ...)
  local o = kwargs({ "scl", "sda", "freq" }, ...)
  if not o.scl or not o.sda then error("I2C needs scl and sda pins", 2) end
  local bus, err = i2c.open({ sda = pinnum(o.sda), scl = pinnum(o.scl), clock = o.freq or 400000 })
  if not bus then oserr(19, "ENODEV", err) end
  return setmetatable({ _bus = bus, id = id }, I2CMeta)
end })

local function addrBytes(m, size)
  size = size or 8
  local n = size // 8
  local p = {}
  for i = n - 1, 0, -1 do p[#p + 1] = string.char((m >> (8 * i)) & 255) end
  return table.concat(p)
end

function I2CMeta.init(self) end
function I2CMeta.deinit(self) if self._bus and self._bus.close then self._bus:close() end end
function I2CMeta.scan(self) return self._bus:scan() end
function I2CMeta.readfrom(self, addr, n)
  local d, err = self._bus:read(addr, n)
  if not d then oserr(19, "ENODEV", err) end
  return d
end
function I2CMeta.readfrom_into(self, addr, buf)
  return fillInto(buf, self:readfrom(addr, #buf))
end
function I2CMeta.writeto(self, addr, data)
  data = toStr(data)
  local ok, err = self._bus:write(addr, data)
  if not ok then oserr(19, "ENODEV", err) end
  return #data
end
function I2CMeta.readfrom_mem(self, addr, memaddr, n, addrsize)
  local d, err = self._bus:writeRead(addr, addrBytes(memaddr, addrsize), n)
  if not d then oserr(19, "ENODEV", err) end
  return d
end
function I2CMeta.readfrom_mem_into(self, addr, memaddr, buf, addrsize)
  return fillInto(buf, self:readfrom_mem(addr, memaddr, #buf, addrsize))
end
function I2CMeta.writeto_mem(self, addr, memaddr, data, addrsize)
  local ok, err = self._bus:write(addr, addrBytes(memaddr, addrsize) .. toStr(data))
  if not ok then oserr(19, "ENODEV", err) end
end
machine.I2C = I2C
machine.SoftI2C = I2C

-- SPI ---------------------------------------------------------------------------------------------------------------------
-- SPI(id, baudrate, polarity, phase, sck, mosi, miso [, cs]): the device drives a chip select pin of its own around every
-- transfer, so spi.open needs one: pass cs, or set upy.config.spi_cs; without either an unused pin of gpio.pins() is taken
local SPI = { MSB = 0, LSB = 1 }
local SPIMeta = {}
SPIMeta.__index = bound(SPIMeta)
setmetatable(SPI, { __call = function(_, id, ...)
  local o = kwargs({ "baudrate", "polarity", "phase", "sck", "mosi", "miso", "cs" }, ...)
  if not o.sck or not o.mosi then error("SPI needs sck and mosi pins", 2) end
  local sck, mosi = pinnum(o.sck), pinnum(o.mosi)
  local miso = o.miso and pinnum(o.miso) or nil
  local cs = o.cs or upy.config.spi_cs
  if not cs then
    local pins = gpio.pins and gpio.pins() or {}
    for i = #pins, 1, -1 do
      if pins[i] ~= sck and pins[i] ~= mosi and pins[i] ~= miso then cs = pins[i]; break end
    end
  end
  if not cs then error("SPI needs a chip select pin: machine.SPI(..., cs=PIN)", 2) end
  local bus, err = spi.open({ sck = sck, mosi = mosi, miso = miso, cs = pinnum(cs),
                              mode = (o.polarity or 0) * 2 + (o.phase or 0), clock = o.baudrate or 1000000 })
  if not bus then oserr(19, "ENODEV", err) end
  return setmetatable({ _bus = bus, id = id }, SPIMeta)
end })
function SPIMeta.init(self) end
function SPIMeta.deinit(self) if self._bus and self._bus.close then self._bus:close() end end
function SPIMeta.write(self, data)
  data = toStr(data)
  local ok, err = self._bus:write(data)
  if not ok then oserr(5, "EIO", err) end
  return #data
end
function SPIMeta.read(self, n, wr)
  local d, err = self._bus:transfer(string.rep(string.char((wr or 0) & 255), n))
  if not d then oserr(5, "EIO", err) end
  return d
end
function SPIMeta.readinto(self, buf, wr) return fillInto(buf, self:read(#buf, wr)) end
function SPIMeta.write_readinto(self, wbuf, rbuf)
  local d, err = self._bus:transfer(toStr(wbuf))
  if not d then oserr(5, "EIO", err) end
  return fillInto(rbuf, d)
end
machine.SPI = SPI
machine.SoftSPI = SPI

-- UART --------------------------------------------------------------------------------------------------------------------
-- UART(id, baudrate, tx, rx): the pins are required here (the device has no fixed UART pins)
local UART = {}
local UARTMeta = {}
UARTMeta.__index = bound(UARTMeta)
setmetatable(UART, { __call = function(_, id, ...)
  local o = kwargs({ "baudrate", "tx", "rx" }, ...)
  if not o.rx then error("UART needs the rx pin (and tx): machine.UART(id, baudrate, tx, rx)", 2) end
  local port, err = uart.open({ rx = pinnum(o.rx), tx = o.tx and pinnum(o.tx) or nil, baud = o.baudrate or 9600 })
  if not port then oserr(19, "ENODEV", err) end
  return setmetatable({ _port = port, id = id }, UARTMeta)
end })
function UARTMeta.init(self) end
function UARTMeta.deinit(self) if self._port.close then self._port:close() end end
function UARTMeta.any(self) return self._port:available() end
function UARTMeta.read(self, n)
  local d = self._port:read(n or 256)
  if not d or d == "" then return nil end   -- None
  return d
end
function UARTMeta.readinto(self, buf)
  local d = self._port:read(#buf)
  if not d or d == "" then return nil end
  fillInto(buf, d)
  return #d
end
function UARTMeta.readline(self)
  local l = self._port:readline()
  if not l then return nil end
  return l .. "\n"
end
function UARTMeta.write(self, data)
  data = toStr(data)
  self._port:write(data)
  return #data
end
function UARTMeta.flush(self) end
function UARTMeta.txdone(self) return true end
function UARTMeta.sendbreak(self) end
machine.UART = UART

-- Timer -------------------------------------------------------------------------------------------------------------------
-- Timer(id).init(mode=Timer.PERIODIC, period=ms, callback=fn) / init(freq=hz, ...); callbacks run while the program sleeps
local Timer = { ONE_SHOT = 0, PERIODIC = 1 }
local TimerMeta = {}
TimerMeta.__index = bound(TimerMeta)
setmetatable(Timer, { __call = function(_, id, ...)
  local self = setmetatable({ id = id or -1, _mode = 1 }, TimerMeta)
  local o = kwargs({ "mode", "period", "callback" }, ...)
  if o.period or o.freq or o.callback then self:init(o) end
  return self
end })
function TimerMeta.deinit(self)
  self._due = nil
  for i = #timers, 1, -1 do if timers[i] == self then table.remove(timers, i) end end
end
function TimerMeta.init(self, ...)
  local o = kwargs({ "mode", "period", "callback" }, ...)
  self:deinit()
  self._mode = o.mode or Timer.PERIODIC
  local period = o.period
  if o.freq then period = 1000 / o.freq end
  if not period or not o.callback then error("Timer.init needs period (or freq) and callback", 2) end
  self._period = math.max(1, period)
  self._cb = o.callback
  self._due = nowMs() + self._period
  timers[#timers + 1] = self
end
function TimerMeta.value(self) return nowMs() end
machine.Timer = Timer

-- RTC ---------------------------------------------------------------------------------------------------------------------
local EPOCH2000 = 946684800
local rtcOffset = 0
local function unixNow()
  local t = os.time and os.time() or 0
  if t < 1600000000 then t = EPOCH2000 + sys.millis() // 1000 end  -- clock not set: counts from 2000-01-01
  return t + rtcOffset
end

local function daysFromCivil(y, m, d)
  y = m <= 2 and y - 1 or y
  local era = y // 400
  local yoe = y - era * 400
  local doy = (153 * (m + (m > 2 and -3 or 9)) + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  return era * 146097 + doe - 719468
end
local function civilFromDays(z)
  z = z + 719468
  local era = z // 146097
  local doe = z - era * 146097
  local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
  local y = yoe + era * 400
  local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
  local mp = (5 * doy + 2) // 153
  local d = doy - (153 * mp + 2) // 5 + 1
  local m = mp + (mp < 10 and 3 or -9)
  return m <= 2 and y + 1 or y, m, d
end

-- the tuple of utime.localtime: {year, month, mday, hour, minute, second, weekday (0 = Monday), yearday}; secs since 2000
local function localtime(secs)
  secs = secs or (unixNow() - EPOCH2000)
  local unix = secs + EPOCH2000
  local days, rem = unix // 86400, unix % 86400
  local y, m, d = civilFromDays(days)
  return { y, m, d, rem // 3600, rem % 3600 // 60, rem % 60, (days + 3) % 7, days - daysFromCivil(y, 1, 1) + 1 }
end
local function mktime(t)
  return (daysFromCivil(t[1], t[2], t[3]) * 86400 + (t[4] or 0) * 3600 + (t[5] or 0) * 60 + (t[6] or 0)) - EPOCH2000
end

local RTC = {}
local RTCMeta = {}
RTCMeta.__index = bound(RTCMeta)
setmetatable(RTC, { __call = function(_, id) return setmetatable({ id = id or 0 }, RTCMeta) end })
-- datetime() -> {year, month, day, weekday, hours, minutes, seconds, subseconds}; datetime(tuple) sets it
function RTCMeta.datetime(self, t)
  if t == nil then
    local l = localtime()
    return { l[1], l[2], l[3], l[7], l[4], l[5], l[6], 0 }
  end
  rtcOffset = rtcOffset + (mktime({ t[1], t[2], t[3], t[5], t[6], t[7] }) - (unixNow() - EPOCH2000))
end
RTCMeta.init = RTCMeta.datetime
function RTCMeta.now(self) return self:datetime() end
machine.RTC = RTC

-- the rest of machine ----------------------------------------------------------------------------------------------------
machine.PWRON_RESET, machine.HARD_RESET, machine.WDT_RESET, machine.DEEPSLEEP_RESET, machine.SOFT_RESET = 1, 2, 3, 4, 5
machine.IDLE, machine.SLEEP, machine.DEEPSLEEP = 1, 2, 4
function machine.reset() if sys.reboot then sys.reboot() end end
machine.soft_reset = machine.reset
function machine.reset_cause() return machine.PWRON_RESET end
function machine.freq(hz) return 360000000 end
function machine.unique_id()
  local mac = (wifi and wifi.status and (wifi.status() or {}).mac) or "00:00:00:00:00:00"
  local p = {}
  for h in mac:gmatch("%x%x") do p[#p + 1] = string.char(tonumber(h, 16)) end
  return table.concat(p)
end
function machine.idle() sleepMs(1) end
function machine.lightsleep(ms) if ms then sleepMs(ms) end end
function machine.deepsleep(ms)
  if sys.deepSleep then sys.deepSleep() end
  if ms then sleepMs(ms) end
end
function machine.disable_irq() return 0 end
function machine.enable_irq(state) end
function machine.time_pulse_us(pin, level, timeout_us)
  local n = gpio.pulse(pinnum(pin), level, timeout_us or 1000000)
  if n == 0 then return -1 end
  return n
end
local WDT = setmetatable({}, { __call = function(_, id, timeout) return { feed = function() end } end })
machine.WDT = WDT

---------------------------------------------------------------------------------------------------------------------------
-- utime (time)
---------------------------------------------------------------------------------------------------------------------------
local TICKS_MAX = 0x3fffffff
local utime = { TICKS_MAX = TICKS_MAX, TICKS_PERIOD = TICKS_MAX + 1 }
upy.utime = utime
upy.time = utime
function utime.sleep(s) sleepMs(math.floor(s * 1000 + 0.5)) end
utime.sleep_ms = sleepMs
function utime.sleep_us(us)
  if us >= 1000 then sleepMs(us // 1000)
  elseif sys.delayUs then sys.delayUs(us) end
end
function utime.ticks_ms() return sys.millis() & TICKS_MAX end
function utime.ticks_us() return (sys.micros and sys.micros() or sys.millis() * 1000) & TICKS_MAX end
utime.ticks_cpu = utime.ticks_us
function utime.ticks_add(t, d) return (t + d) & TICKS_MAX end
function utime.ticks_diff(a, b) return ((a - b + 0x20000000) & TICKS_MAX) - 0x20000000 end
function utime.time() return unixNow() - EPOCH2000 end   -- seconds since 2000-01-01, as on the ESP32 port
function utime.time_ns() return (unixNow() - EPOCH2000) * 1000000000 end
utime.localtime = localtime
utime.gmtime = localtime
utime.mktime = mktime

---------------------------------------------------------------------------------------------------------------------------
-- network
---------------------------------------------------------------------------------------------------------------------------
local network = { STA_IF = 0, AP_IF = 1, STAT_IDLE = 1000, STAT_CONNECTING = 1001, STAT_WRONG_PASSWORD = 202,
                  STAT_NO_AP_FOUND = 201, STAT_CONNECT_FAIL = 1, STAT_GOT_IP = 1010 }
upy.network = network
local WLANMeta = {}
WLANMeta.__index = bound(WLANMeta)
local wlans = {}
network.WLAN = setmetatable({}, { __call = function(_, iface)
  iface = iface or 0
  wlans[iface] = wlans[iface] or setmetatable({ _if = iface, _active = false, _fail = nil }, WLANMeta)
  return wlans[iface]
end })
function WLANMeta.active(self, on)
  if on == nil then return self._active end
  self._active = on and true or false
  if not on and self._if == 0 and net.disconnect then net.disconnect() end
  return self._active
end
function WLANMeta.connect(self, ssid, password)
  if self._if ~= 0 then return end
  if not ssid then ssid = net.saved and net.saved() end
  self._active = true
  local ok, err = net.connect(ssid, password or "")
  self._fail = (not ok) and err or nil
end
function WLANMeta.disconnect(self) if net.disconnect then net.disconnect() end end
function WLANMeta.isconnected(self) return self._if == 0 and net.connected() and true or false end
function WLANMeta.status(self, what)
  if what == "rssi" then return (wifi and wifi.status and (wifi.status() or {}).rssi) or 0 end
  if self:isconnected() then return network.STAT_GOT_IP end
  if self._fail then
    if tostring(self._fail):lower():find("password") then return network.STAT_WRONG_PASSWORD end
    if tostring(self._fail):lower():find("not found") or tostring(self._fail):lower():find("no ap") then return network.STAT_NO_AP_FOUND end
    return network.STAT_CONNECT_FAIL
  end
  return network.STAT_IDLE
end
-- ifconfig() -> {ip, netmask, gateway, dns}
function WLANMeta.ifconfig(self)
  local st = wifi and wifi.status and wifi.status() or {}
  local ip = net.ip()
  if ip == nil or ip == "" then ip = "0.0.0.0" end
  local gw = st.gateway or ip:gsub("%d+$", "1")
  return { ip, st.netmask or "255.255.255.0", gw, st.dns or gw }
end
-- config("ssid") / config("mac") / config("rssi") / config(key=value) (the last ones are accepted and ignored)
function WLANMeta.config(self, what)
  if type(what) ~= "string" then return end
  if what == "ssid" or what == "essid" then return net.ssid() end
  if what == "mac" then return machine.unique_id() end
  if what == "rssi" then return self:status("rssi") end
  if what == "hostname" then return sys.hostname and sys.hostname() or "arch-esp" end
end
-- scan() -> list of {ssid, bssid, channel, RSSI, authmode, hidden}
function WLANMeta.scan(self)
  local list = net.scan()
  local out = {}
  for i, a in ipairs(list or {}) do
    out[i] = { a.ssid, "", a.channel or 0, a.rssi, a.open and 0 or 3, false }
  end
  return out
end
function network.hostname(n) end
function network.phy_mode() end

---------------------------------------------------------------------------------------------------------------------------
-- ujson
---------------------------------------------------------------------------------------------------------------------------
local ujson = {}
upy.ujson = ujson
local jsonDriver
local function esc(s)
  return '"' .. s:gsub('[%c"\\]', function(c)
    local m = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t", ["\b"] = "\\b", ["\f"] = "\\f" }
    return m[c] or string.format("\\u%04x", c:byte())
  end) .. '"'
end
local function encode(v, out, depth)
  if depth > 32 then error("ValueError: json nested too deep", 0) end
  local t = type(v)
  if t == "nil" then out[#out + 1] = "null"
  elseif t == "boolean" then out[#out + 1] = tostring(v)
  elseif t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then error("ValueError: json number", 0) end
    out[#out + 1] = math.type(v) == "integer" and tostring(v) or string.format("%.14g", v)
  elseif t == "string" then out[#out + 1] = esc(v)
  elseif t == "table" then
    if #v > 0 or next(v) == nil then
      out[#out + 1] = "["
      for i = 1, #v do
        if i > 1 then out[#out + 1] = ", " end
        encode(v[i], out, depth + 1)
      end
      out[#out + 1] = "]"
    else
      local keys = {}
      for k in pairs(v) do keys[#keys + 1] = tostring(k) end
      table.sort(keys)
      out[#out + 1] = "{"
      for i, k in ipairs(keys) do
        if i > 1 then out[#out + 1] = ", " end
        out[#out + 1] = esc(k) .. ": "
        local val = v[k]
        if val == nil then val = v[tonumber(k)] end
        encode(val, out, depth + 1)
      end
      out[#out + 1] = "}"
    end
  else error("TypeError: can't convert " .. t .. " to json", 0) end
end
function ujson.dumps(v)
  local out = {}
  encode(v, out, 0)
  return table.concat(out)
end
function ujson.loads(text)
  if not jsonDriver then jsonDriver = driver.load("json") end
  if not jsonDriver then error("ValueError: the json driver is not installed", 0) end
  local v, err = jsonDriver.decode(text)
  if v == nil and err then error("ValueError: " .. tostring(err), 0) end
  return v
end
function ujson.dump(v, f) f:write(ujson.dumps(v)) end
function ujson.load(f) return ujson.loads(f:read("a")) end
upy.json = ujson

---------------------------------------------------------------------------------------------------------------------------
-- urequests (net.request): get/post/put/delete/head/patch(url, data=, json=, headers=) -> response
---------------------------------------------------------------------------------------------------------------------------
local urequests = {}
upy.urequests = urequests
local reasons = { [200] = "OK", [201] = "Created", [204] = "No Content", [301] = "Moved Permanently", [302] = "Found",
                  [400] = "Bad Request", [401] = "Unauthorized", [403] = "Forbidden", [404] = "Not Found",
                  [500] = "Internal Server Error" }
function urequests.request(method, url, ...)
  local o = kwargs({ "data", "json", "headers" }, ...)
  local headers = {}
  for k, v in pairs(o.headers or {}) do headers[k] = v end
  local body = o.data
  if o.json ~= nil then
    body = ujson.dumps(o.json)
    headers["Content-Type"] = headers["Content-Type"] or "application/json"
  end
  if body ~= nil then body = toStr(body) end
  local status, text = net.request({ url = url, method = method, headers = headers, body = body })
  if not status then error("OSError: [Errno 118] EHOSTUNREACH " .. tostring(text), 2) end
  local r = { status_code = status, reason = reasons[status] or "", text = text, content = text, headers = {} }
  function r.json() return ujson.loads(text) end
  function r.close() end
  return r
end
for _, m in ipairs({ "get", "post", "put", "delete", "head", "patch" }) do
  urequests[m] = function(url, ...) return urequests.request(m:upper(), url, ...) end
end
upy.requests = urequests

---------------------------------------------------------------------------------------------------------------------------
-- usocket (socket.tcp / socket.udp): socket.socket(), connect((host, port)), send, sendall, recv, close, settimeout
---------------------------------------------------------------------------------------------------------------------------
local usocket = { AF_INET = 2, SOCK_STREAM = 1, SOCK_DGRAM = 2, IPPROTO_TCP = 6, IPPROTO_UDP = 17, SOL_SOCKET = 1, SO_REUSEADDR = 2 }
upy.usocket = usocket
local SockMeta = {}
SockMeta.__index = bound(SockMeta)
function usocket.socket(af, typ)
  local s = setmetatable({ _typ = typ or 1 }, SockMeta)
  return s
end
local function ensure(self)
  if not self._s then
    local s, err
    if self._typ == 2 then s, err = socket.udp() else s, err = socket.tcp() end
    if not s then oserr(113, "EHOSTUNREACH", err) end
    self._s = s
    if self._timeout then s:settimeout(self._timeout) end
  end
  return self._s
end
function SockMeta.settimeout(self, t) self._timeout = t; if self._s then self._s:settimeout(t) end end
function SockMeta.setblocking(self, b) self:settimeout(b and nil or 0) end
function SockMeta.setsockopt() end
function SockMeta.connect(self, addr)
  local ok, err = ensure(self):connect(addr[1], addr[2])
  if not ok then oserr(111, "ECONNREFUSED", err) end
end
function SockMeta.send(self, data)
  data = toStr(data)
  local n, err = ensure(self):send(data)
  if not n then oserr(104, "ECONNRESET", err) end
  return n
end
SockMeta.sendall = SockMeta.send
function SockMeta.recv(self, n)
  local d, err, partial = ensure(self):receive(n or 1024)
  if d then return d end
  if partial and partial ~= "" then return partial end
  if err == "closed" then return "" end
  oserr(110, "ETIMEDOUT", err)
end
function SockMeta.close(self) if self._s then self._s:close(); self._s = nil end end
function SockMeta.makefile(self) return self end
function usocket.getaddrinfo(host, port)
  local ip = net.resolve(host)
  if not ip then oserr(-2, "EAI_NONAME", host) end
  return { { 2, 1, 0, "", { ip, port } } }
end
upy.socket = usocket

---------------------------------------------------------------------------------------------------------------------------
-- ubinascii, uhashlib, ustruct, uos, gc
---------------------------------------------------------------------------------------------------------------------------
local ubinascii = {}
upy.ubinascii = ubinascii
function ubinascii.hexlify(s, sep)
  s = toStr(s)
  local p = {}
  for i = 1, #s do p[i] = string.format("%02x", s:byte(i)) end
  return table.concat(p, sep or "")
end
function ubinascii.unhexlify(h)
  if #h % 2 == 1 then error("ValueError: odd-length string", 0) end
  return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end))
end
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
function ubinascii.b2a_base64(s, newline)
  s = toStr(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = s:byte(i, i + 2)
    local n = (a << 16) | ((b or 0) << 8) | (c or 0)
    local q = { (n >> 18) & 63, (n >> 12) & 63, (n >> 6) & 63, n & 63 }
    for j = 1, 4 do
      if j <= (c and 4 or b and 3 or 2) then out[#out + 1] = B64:sub(q[j] + 1, q[j] + 1) else out[#out + 1] = "=" end
    end
  end
  return table.concat(out) .. (newline == false and "" or "\n")
end
function ubinascii.a2b_base64(s)
  s = s:gsub("[^%w%+/=]", "")
  local out, bits, nb = {}, 0, 0
  for ch in s:gmatch("[%w%+/]") do
    bits = (bits << 6) | (B64:find(ch, 1, true) - 1)
    nb = nb + 6
    if nb >= 8 then
      nb = nb - 8
      out[#out + 1] = string.char((bits >> nb) & 255)
      bits = bits & ((1 << nb) - 1)
    end
  end
  return table.concat(out)
end
function ubinascii.crc32(s, crc)
  crc = ~(crc or 0) & 0xffffffff
  for i = 1, #s do
    crc = crc ~ s:byte(i)
    for _ = 1, 8 do crc = (crc >> 1) ~ (0xEDB88320 & -(crc & 1)) end
  end
  return ~crc & 0xffffffff
end

local uhashlib = {}
upy.uhashlib = uhashlib
local function rol(x, n) return ((x << n) | (x >> (32 - n))) & 0xffffffff end
local function ror(x, n) return ((x >> n) | (x << (32 - n))) & 0xffffffff end
local K256 = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01,
  0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
  0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08,
  0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2 }
local function sha256(msg)
  local h = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }
  local len = #msg
  msg = msg .. "\128" .. string.rep("\0", (55 - len) % 64) .. string.pack(">I8", len * 8)
  for chunk = 1, #msg, 64 do
    local w = { string.unpack(">I4I4I4I4I4I4I4I4I4I4I4I4I4I4I4I4", msg, chunk) }
    for i = 17, 64 do
      local s0 = ror(w[i - 15], 7) ~ ror(w[i - 15], 18) ~ (w[i - 15] >> 3)
      local s1 = ror(w[i - 2], 17) ~ ror(w[i - 2], 19) ~ (w[i - 2] >> 10)
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff
    end
    local a, b, c, d, e, f, g, hh = table.unpack(h)
    for i = 1, 64 do
      local S1 = ror(e, 6) ~ ror(e, 11) ~ ror(e, 25)
      local ch = (e & f) ~ (~e & g)
      local t1 = (hh + S1 + ch + K256[i] + w[i]) & 0xffffffff
      local S0 = ror(a, 2) ~ ror(a, 13) ~ ror(a, 22)
      local maj = (a & b) ~ (a & c) ~ (b & c)
      local t2 = (S0 + maj) & 0xffffffff
      hh, g, f, e, d, c, b, a = g, f, e, (d + t1) & 0xffffffff, c, b, a, (t1 + t2) & 0xffffffff
    end
    local v = { a, b, c, d, e, f, g, hh }
    for i = 1, 8 do h[i] = (h[i] + v[i]) & 0xffffffff end
  end
  return string.pack(">I4I4I4I4I4I4I4I4", table.unpack(h))
end
local function sha1(msg)
  local h0, h1, h2, h3, h4 = 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0
  local len = #msg
  msg = msg .. "\128" .. string.rep("\0", (55 - len) % 64) .. string.pack(">I8", len * 8)
  for chunk = 1, #msg, 64 do
    local w = { string.unpack(">I4I4I4I4I4I4I4I4I4I4I4I4I4I4I4I4", msg, chunk) }
    for i = 17, 80 do w[i] = rol(w[i - 3] ~ w[i - 8] ~ w[i - 14] ~ w[i - 16], 1) end
    local a, b, c, d, e = h0, h1, h2, h3, h4
    for i = 1, 80 do
      local f, k
      if i <= 20 then f, k = (b & c) | (~b & d), 0x5A827999
      elseif i <= 40 then f, k = b ~ c ~ d, 0x6ED9EBA1
      elseif i <= 60 then f, k = (b & c) | (b & d) | (c & d), 0x8F1BBCDC
      else f, k = b ~ c ~ d, 0xCA62C1D6 end
      local t = (rol(a, 5) + (f & 0xffffffff) + e + k + w[i]) & 0xffffffff
      e, d, c, b, a = d, c, rol(b, 30), a, t
    end
    h0, h1, h2, h3, h4 = (h0 + a) & 0xffffffff, (h1 + b) & 0xffffffff, (h2 + c) & 0xffffffff, (h3 + d) & 0xffffffff, (h4 + e) & 0xffffffff
  end
  return string.pack(">I4I4I4I4I4", h0, h1, h2, h3, h4)
end
local function hasher(fn)
  return function(data)
    local buf = { data and toStr(data) or "" }
    local o = {}
    function o.update(d) buf[#buf + 1] = toStr(d) end
    function o.digest() return fn(table.concat(buf)) end
    function o.hexdigest() return ubinascii.hexlify(o.digest()) end
    return o
  end
end
uhashlib.sha256 = hasher(sha256)
uhashlib.sha1 = hasher(sha1)

local ustruct = {}
upy.ustruct = ustruct
local function fmt(f)
  -- MicroPython sizes: l and L are 4 bytes, q and Q 8, ? one byte; "<" ">" "=" "@" and "!" as in Python
  return (f:gsub("[lLqQ?]", { l = "i4", L = "I4", q = "i8", Q = "I8", ["?"] = "B" }))
end
function ustruct.pack(f, ...) return string.pack(fmt(f), ...) end
function ustruct.unpack(f, data, offset)
  local r = table.pack(string.unpack(fmt(f), toStr(data), (offset or 0) + 1))
  r.n = nil
  r[#r] = nil   -- the position after the data
  return r
end
function ustruct.calcsize(f) return string.packsize(fmt(f)) end

local uos = {}
upy.uos = uos
upy.os = uos
function uos.listdir(path)
  local l, err = fs.list(path or ".")
  if not l then oserr(2, "ENOENT", err) end
  for i, n in ipairs(l) do l[i] = n:gsub("/$", "") end
  return l
end
function uos.mkdir(p) local ok, err = fs.mkdir(p); if not ok and err then oserr(17, "EEXIST", err) end end
function uos.remove(p) local ok, err = fs.remove(p); if not ok and err then oserr(2, "ENOENT", err) end end
uos.rmdir = uos.remove
function uos.rename(a, b) local ok, err = fs.rename(a, b); if not ok and err then oserr(2, "ENOENT", err) end end
function uos.getcwd() return fs.cwd() end
function uos.chdir(p) return fs.chdir(p) end
function uos.stat(p)
  local st = fs.stat(p)
  if not st then oserr(2, "ENOENT", p) end
  local isdir = st.mode == "directory" or st.isdir
  return { isdir and 0x4000 or 0x8000, 0, 0, 0, 0, 0, st.size or 0, 0, st.mtime or 0, 0 }
end
function uos.uname()
  return { sysname = "esp32", nodename = sys.hostname and sys.hostname() or "arch-esp", release = "1.0.0",
           version = "arch-esp", machine = "ESP32P4 module with ESP32-P4" }
end
function uos.urandom(n)
  local p = {}
  for i = 1, n do p[i] = string.char(math.random(0, 255)) end
  return table.concat(p)
end
function uos.getenv(k) return os.getenv and os.getenv(k) or nil end
upy.gc = {
  collect = function() collectgarbage() end,
  mem_alloc = function() return math.floor(collectgarbage("count") * 1024) end,
  mem_free = function()
    local m = sys.mem and sys.mem()
    return m and (m.psramFree or m.free) or 0
  end,
  enable = function() collectgarbage("restart") end,
  disable = function() collectgarbage("stop") end,
}

-- upy.run(main): runs a MicroPython-style main loop until it ends or an error stops it, and shows pins etc. safely off
function upy.run(main)
  local ok, err = xpcall(main, function(e) return debug and debug.traceback and debug.traceback(e, 2) or e end)
  if not ok then print(err) end
  return ok
end

return upy

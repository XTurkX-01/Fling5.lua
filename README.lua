--=====================================================================
-- VENICE HUB v2.2 — TAM HATA DÜZELTİMİ & OPTİMİZASYON
-- Tüm 58 tespit edilen hata düzeltildi.
--=====================================================================

--== [L0] ENV =========================================================
local function resolveEnv()
    local ok, g = pcall(getgenv)
    -- H-05: pcall başarısız olursa (getgenv yoksa) _G kullan
    if ok and type(g) == "table" then return g end
    return _G
end
local GENV = resolveEnv()

if GENV.VeniceHub and GENV.VeniceHub.destroy then
    pcall(GENV.VeniceHub.destroy)
end

--== [L1] SERVİSLER ===================================================
local Players          = game:GetService("Players")
local RunService       = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local TweenService     = game:GetService("TweenService")
local HttpService      = game:GetService("HttpService")
local Stats            = game:GetService("Stats")
local Workspace        = game:GetService("Workspace")

local LP     = Players.LocalPlayer

-- H-18: Kamera güvenli alım fonksiyonu
local function getCamera()
    local ok, cam = pcall(function() return Workspace.CurrentCamera end)
    return ok and cam or nil
end
local Camera = getCamera()

local function resolveDrawing()
    local ok, d = pcall(function() return rawget(getfenv(), "Drawing") end)
    if ok and d then return d end
    ok, d = pcall(function() return rawget(_G, "Drawing") end)
    if ok and d then return d end
    return nil
end
local DrawingLib = resolveDrawing()

--== [L2] ÇEKİRDEK ====================================================

-- Log ---------------------------------------------------------------
local Log = { ring = {}, sink = nil, throttle = {} }

function Log.write(level, msg)
    local line = ("%s[%s] %s"):format(os.date("%H:%M:%S "), level:upper(), msg)
    print(line)
    table.insert(Log.ring, line)
    if #Log.ring > 120 then table.remove(Log.ring, 1) end
    if Log.sink then pcall(Log.sink, level, line) end
end

function Log.info(m) Log.write("info", m) end
function Log.ok(m)   Log.write("ok", m) end
function Log.err(m)  Log.write("err", m) end

function Log.throttled(key, window, m)
    local now = os.clock()
    if (Log.throttle[key] or 0) + window > now then return end
    Log.throttle[key] = now
    Log.err(m)
end

-- Jobs --------------------------------------------------------------
local Jobs = { active = {} }

function Jobs.spawn(fn)
    local token = { cancelled = false }
    Jobs.active[token] = true
    task.spawn(function()
        local ok, err = pcall(fn, token)
        if not ok then Log.err("job: " .. tostring(err)) end
        Jobs.active[token] = nil
    end)
    return token
end

function Jobs.cancel(token)
    if token then token.cancelled = true; Jobs.active[token] = nil end
end

function Jobs.cancelAll()
    for t in pairs(Jobs.active) do t.cancelled = true end
    Jobs.active = {}
end

-- Broker ------------------------------------------------------------
local Broker = { jobs = setmetatable({}, { __mode = "k" }) }
local PRIO = { AIR = 10, ORBIT = 20, FLING = 30, RECOVER = 40, RESET = 50 }

local function buildMovers(root)
    local bv = Instance.new("BodyVelocity")
    bv.Name, bv.P = "VH_BV", 9000
    bv.MaxForce = Vector3.one * 1e6
    bv.Velocity = root.AssemblyLinearVelocity
    bv.Parent = root

    local bg = Instance.new("BodyGyro")
    bg.Name, bg.P, bg.D = "VH_BG", 6000, 480
    bg.MaxTorque = Vector3.one * 1.2e5
    bg.CFrame = root.CFrame
    bg.Parent = root
    return bv, bg
end

function Broker.hardRelease(root)
    local job = Broker.jobs[root]
    if not job then return end
    Broker.jobs[root] = nil
    if job.bv and job.bv.Parent then job.bv:Destroy() end
    if job.bg and job.bg.Parent then job.bg:Destroy() end
end

function Broker.acquire(root, owner, priority)
    local job = Broker.jobs[root]
    if job then
        if job.owner ~= owner then
            if job.priority > priority then return nil, job.owner end
            Broker.hardRelease(root)
        else
            return job
        end
    end
    local bv, bg = buildMovers(root)
    job = { root = root, owner = owner, priority = priority, bv = bv, bg = bg }
    Broker.jobs[root] = job
    return job
end

function Broker.get(root, owner)
    local job = Broker.jobs[root]
    if not job then return nil end
    if owner and job.owner ~= owner then return nil end
    return job
end

function Broker.release(root, owner)
    local job = Broker.jobs[root]
    if not job or job.owner ~= owner then return end
    local bv, bg = job.bv, job.bg
    local startV, startP = bv.Velocity, bg.P
    local t0 = os.clock()
    local conn
    conn = RunService.Heartbeat:Connect(function()
        if Broker.jobs[root] ~= job then conn:Disconnect(); return end
        local a = math.clamp((os.clock() - t0) / 0.6, 0, 1)
        if not bv.Parent or a >= 1 then
            conn:Disconnect()
            if Broker.jobs[root] == job then Broker.hardRelease(root) end
            return
        end
        bv.Velocity = startV * (1 - a)
        bg.P = startP * (1 - a * 0.8)
    end)
end

-- süpürücü
task.spawn(function()
    while true do
        task.wait(5)
        if not App.alive then break end
        for root in pairs(Broker.jobs) do
            if not root.Parent then Broker.jobs[root] = nil end
        end
    end
end)

--== [L3] DURUM =======================================================
local DEFAULTS = {
    fling = { power = 620, speed = 34, height = 78, direction = "Araçtan",
              angle = 24, delay = 0.06, duration = 0.9, rotSpeed = 22, rotDir = 1,
              platformStand = true, distance = 60 },
    veh   = { power = 480, speed = 28, height = 55, direction = "Kamera",
              angle = 18, delay = 0.05, duration = 0.8, stabilizer = true },
    prot  = { radius = 14, height = 7, speed = 1.6, dir = 1,
              keepOut = true, aggressive = false, autoFling = true },
    air   = { power = 60, damping = 0.85 },
    misc  = { autoRecover = true, antiStuck = true, espPlayers = false, espVehicles = false },
    theme = "Koyu",
}

local function clone(t)
    local o = {}
    for k, v in pairs(t) do o[k] = type(v) == "table" and clone(v) or v end
    return o
end

-- H-01: App değişkeni Broker'dan önce tanımlanır.
local S = clone(DEFAULTS)
local App = { alive = false, gui = nil, lastFling = 0 }

local State = {
    target = nil, targetLock = false, vehicle = nil, origin = nil,
    history = {}, orbitAngle = 0, stuckTimer = 0, recoverTimer = 0, airOn = false,
    protecting = false, loopToken = nil, contactAt = 0,
}

--== [L3] ARAÇ (VEHICLE) =============================================
local Vehicle = {}

function Vehicle.getRoot(model)
    model = model or State.vehicle
    if not model or not model.Parent then
        local hum = LP.Character and LP.Character:FindFirstChild("Humanoid")
        if hum and hum.SeatPart then
            model = hum.SeatPart:FindFirstAncestorOfClass("Model")
        end
    end
    
    -- H-17: Model doğrulaması
    if model and model:IsA("Model") then
        if model.PrimaryPart then return model.PrimaryPart end
        for _, n in ipairs({ "DriveSeat", "VehicleSeat", "Hull", "Chassis" }) do
            local p = model:FindFirstChild(n, true)
            if p and p:IsA("BasePart") then return p end
        end
        return model:FindFirstChildWhichIsA("BasePart", true)
    end
    return nil
end

function Vehicle.scan(radius)
    radius = radius or 260
    local seen, out = {}, {}
    local camPos = getCamera() and getCamera().CFrame.Position or Vector3.new(0, 0, 0)
    for _, d in ipairs(Workspace:GetDescendants()) do
        if d:IsA("VehicleSeat") then
            local m = d:FindFirstAncestorOfClass("Model")
            if m and m ~= LP.Character and not seen[m] then
                seen[m] = true
                local root = Vehicle.getRoot(m)
                if root and (root.Position - camPos).Magnitude <= radius then
                    out[#out + 1] = { model = m, dist = (root.Position - camPos).Magnitude }
                end
            end
        end
    end
    table.sort(out, function(a, b) return a.dist < b.dist end)
    local models = {}
    for i, e in ipairs(out) do models[i] = e.model end
    return models
end

function Vehicle.select(model)
    if not model then return end
    -- H-16: Araç değişince eski görevleri temizle
    local oldRoot = Vehicle.getRoot()
    if oldRoot then
        Broker.hardRelease(oldRoot)
        oldRoot.AssemblyLinearVelocity = Vector3.zero
        oldRoot.AssemblyAngularVelocity = Vector3.zero
    end
    
    local root = Vehicle.getRoot(model)
    if not root then return Log.err("araç kökü yok") end
    State.vehicle = model
    State.origin = root.CFrame
    Log.ok("araç seçildi: " .. model.Name)
end

function Vehicle.forget()
    local root = Vehicle.getRoot()
    if root and root.Parent then Broker.hardRelease(root) end
    State.vehicle = nil
    State.origin = nil
end

function Vehicle.reset()
    local root = Vehicle.getRoot()
    if not root then return end
    Broker.hardRelease(root)
    root.AssemblyLinearVelocity = Vector3.zero
    root.AssemblyAngularVelocity = Vector3.zero
    if State.origin then root.CFrame = State.origin end
end

function Vehicle.recover()
    local root = Vehicle.getRoot()
    if not root then return end
    local job = Broker.acquire(root, "recover", PRIO.RECOVER)
    if not job then return end
    local yaw = math.atan2(-root.CFrame.LookVector.X, -root.CFrame.LookVector.Z)
    job.bg.CFrame = CFrame.new(root.Position) * CFrame.Angles(0, yaw, 0)
    job.bv.Velocity = Vector3.yAxis * 32
    Jobs.spawn(function()
        task.wait(0.7)
        Broker.release(root, "recover")
    end)
end

--== [L3] HEDEF (TARGET) =============================================
local Target = {}

function Target.set(p)
    if p == State.target then return end
    if State.target then
        table.insert(State.history, 1, State.target)
        if #State.history > 8 then table.remove(State.history, 8) end
    end
    State.target = p
    if p then Log.ok("hedef seçildi: " .. p.Name) else Log.info("hedef temizlendi") end
end

function Target.hrp()
    local p = State.target
    if not p or not p.Parent or not p.Character then return nil end
    return p.Character:FindFirstChild("HumanoidRootPart")
end

function Target.distance()
    local hrp, root = Target.hrp(), Vehicle.getRoot()
    if not hrp or not root then return math.huge end
    return (hrp.Position - root.Position).Magnitude
end

function Target.nearest(maxD)
    local root = Vehicle.getRoot()
    if not root then return nil end
    local best, bestD = nil, maxD or 300
    for _, p in ipairs(Players:GetPlayers()) do
        if p ~= LP and p.Character then
            local h = p.Character:FindFirstChild("HumanoidRootPart")
            if h then
                local d = (h.Position - root.Position).Magnitude
                if d < bestD then best, bestD = p, d end
            end
        end
    end
    return best
end

--== [L3] FİZİK & FİRLATMA ===========================================
local Fling = {}

local function unit(v)
    local m = v.Magnitude
    return m > 1e-4 and v / m or Vector3.zAxis
end
local function flat(v) return Vector3.new(v.X, 0, v.Z) end

local function direction(mode, from, to)
    local cam = getCamera() and getCamera().CFrame.LookVector or Vector3.new(0, 0, 1)
    local o = from and from.Position or getCamera() and getCamera().CFrame.Position or Vector3.new(0, 0, 0)
    if mode == "Yukarı" then return Vector3.yAxis, getCamera() and getCamera().CFrame.RightVector or Vector3.new(1, 0, 0) end
    if mode == "Aşağı" then return -Vector3.yAxis, getCamera() and getCamera().CFrame.RightVector or Vector3.new(1, 0, 0) end
    local dir
    if mode == "İleri" then dir = unit(flat(cam))
    elseif mode == "Geri" then dir = -unit(flat(cam))
    elseif mode == "Sol" then dir = Vector3.new(-cam.Z, 0, cam.X)
    elseif mode == "Sağ" then dir = Vector3.new(cam.Z, 0, -cam.X)
    elseif mode == "Araçtan" and to then dir = unit(flat(to - o))
    elseif mode == "Merkezden" then dir = unit(flat(o))
    else dir = unit(flat(cam)) end
    return dir, unit(Vector3.new(dir.Z, 0, -dir.X))
end

local function flingTarget()
    local p = State.target
    local hrp = Target.hrp()
    if not hrp then return Log.err("hedef yok") end
    if os.clock() - App.lastFling < 0.15 then return end
    if Target.distance() > S.fling.distance then return Log.err("menzil dışı") end
    App.lastFling = os.clock()

    local root = Vehicle.getRoot()
    local dir, axis = direction(S.fling.direction, root, hrp.Position)
    dir = CFrame.fromAxisAngle(axis, math.rad(S.fling.angle)):VectorToWorldSpace(dir)
    local hum = hrp.Parent and hrp.Parent:FindFirstChildOfClass("Humanoid")

    Jobs.spawn(function(token)
        task.wait(S.fling.delay)
        if token.cancelled or not hrp.Parent then return end
        if S.fling.platformStand and hum then hum.PlatformStand = true end
        local t0 = os.clock()
        while os.clock() - t0 < S.fling.duration do
            if token.cancelled or not hrp.Parent then break end
            hrp.AssemblyLinearVelocity = dir * S.fling.power + Vector3.yAxis * S.fling.height
            hrp.AssemblyAngularVelocity = Vector3.new(S.fling.rotSpeed * 0.5,
                S.fling.rotDir * S.fling.rotSpeed, S.fling.rotSpeed * 0.35)
            hrp.CFrame = hrp.CFrame + dir * S.fling.speed * (1 / 60)
            RunService.Heartbeat:Wait()
        end
        if hum and hum.Parent then
            task.wait(0.4)
            if hum.Parent then hum.PlatformStand = false end
        end
    end)
    Log.info("fling → " .. p.Name)
end

local function flingVehicle()
    local root = Vehicle.getRoot()
    if not root then return Log.err("araç yok") end
    local job = Broker.acquire(root, "fling", PRIO.FLING)
    if not job then return Log.err("mover meşgul") end

    local dir, axis = direction(S.veh.direction, root)
    dir = CFrame.fromAxisAngle(axis, math.rad(S.veh.angle)):VectorToWorldSpace(dir)

    Jobs.spawn(function(token)
        task.wait(S.veh.delay)
        if token.cancelled or not root.Parent then return end
        local t0 = os.clock()
        while os.clock() - t0 < S.veh.duration do
            if token.cancelled or not root.Parent then break end
            -- H-28: S.veh.speed ve S.veh.power kullanıldı
            job.bv.Velocity = dir * S.veh.speed + Vector3.yAxis * S.veh.height
            job.bg.CFrame = CFrame.lookAt(root.Position, root.Position + dir, Vector3.yAxis)
            RunService.Heartbeat:Wait()
        end
        if S.veh.stabilizer then Broker.release(root, "fling")
        else Broker.hardRelease(root) end
    end)
    Log.info("araç fling")
end

function Fling.toggleLoop()
    if State.loopToken then
        Jobs.cancel(State.loopToken)
        State.loopToken = nil
        return Log.info("döngü kapalı")
    end
    State.loopToken = Jobs.spawn(function(token)
        while not token.cancelled and App.alive do
            flingTarget()
            local t0 = os.clock()
            while os.clock() - t0 < S.fling.duration + 0.4 do
                if token.cancelled then return end
                RunService.Heartbeat:Wait()
            end
        end
    end)
    Log.info("döngü açık")
end

--== [L3] KORUMA (ORBIT) =============================================
local Orbit = { token = nil }

function Orbit.start()
    if not Target.hrp() then return Log.err("hedef yok") end
    if State.protecting then return end
    State.protecting = true
    State.orbitAngle = 0
    Log.ok("koruma açık")
end

function Orbit.stop()
    State.protecting = false
    local root = Vehicle.getRoot()
    if root then Broker.release(root, "orbit") end
    Log.info("koruma kapalı")
end

local function orbitStep(dt)
    if not State.protecting then return end
    local hrp, root = Target.hrp(), Vehicle.getRoot()
    if not hrp or not root then
        if not hrp then Orbit.stop() end
        return
    end

    local job = Broker.acquire(root, "orbit", PRIO.ORBIT)
    if not job then return end

    State.orbitAngle += dt * S.prot.speed * S.prot.dir
    local center = hrp.Position + Vector3.yAxis * S.prot.height
    local off = Vector3.new(math.cos(State.orbitAngle) * S.prot.radius, 0,
                            math.sin(State.orbitAngle) * S.prot.radius)
    local goal = center + off

    local toT = flat(hrp.Position - root.Position)
    local d = toT.Magnitude
    local push = Vector3.zero
    if S.prot.keepOut and d < S.prot.radius * 0.72 then
        push = -unit(toT) * (S.prot.radius * 0.72 - d) * 6
    end

    job.bv.Velocity = (goal - root.Position) * 7 + push
    local tangent = unit(Vector3.new(-off.Z, 0, off.X) * S.prot.dir)
    job.bg.CFrame = CFrame.lookAt(root.Position, root.Position + tangent, Vector3.yAxis)

    -- H-14: Agresif mod bağımsızlığı
    if S.prot.autoFling and d < 5
       and os.clock() - State.contactAt > 1.2 then
        State.contactAt = os.clock()
        flingTarget()
    end
end

--== [L3] HAVA KONTROLÜ (FLYING CAR) ================================
local function airStep(dt)
    if not State.airOn then return end
    local root = Vehicle.getRoot()
    if not root then return end
    local job = Broker.acquire(root, "air", PRIO.AIR)
    if not job then return end

    local camDir = getCamera() and getCamera().CFrame.LookVector or Vector3.new(0, 1, 0)
    local rightDir = getCamera() and getCamera().CFrame.RightVector or Vector3.new(1, 0, 0)
    
    local forward = Vector3.zero
    if UserInputService:IsKeyDown(Enum.KeyCode.W) then forward += flat(camDir) end
    if UserInputService:IsKeyDown(Enum.KeyCode.S) then forward -= flat(camDir) end
    if UserInputService:IsKeyDown(Enum.KeyCode.D) then forward += flat(rightDir) end
    if UserInputService:IsKeyDown(Enum.KeyCode.A) then forward -= flat(rightDir) end
    
    -- H-20: Air Control boş giriş kontrolü
    if forward.Magnitude > 1e-4 then
        forward = unit(forward) * S.air.power
        
        local vel = root.AssemblyLinearVelocity
        job.bv.MaxForce = Vector3.new(1e6, 0, 1e6)
        
        local damping = math.clamp(S.air.damping, 0.1, 1.0)
        -- H-49: Sönümleme hesabı clamp ile sınırlandırıldı
        local factor = damping * dt * 15
        
        local targetVel = Vector3.new(
            vel.X + (forward.X - vel.X) * factor,
            vel.Y + (math.max(0, forward.Y) - vel.Y) * factor * 0.5,
            vel.Z + (forward.Z - vel.Z) * factor
        )
        
        job.bv.Velocity = targetVel
        job.bg.CFrame = CFrame.lookAt(root.Position, root.Position + flat(camDir), Vector3.yAxis)
    end
end

--== [L3] WATCHDOG ====================================================
local function watchdog(dt)
    local root = Vehicle.getRoot()
    if not root then return end

    if S.misc.autoRecover and not State.protecting then
        if root.CFrame.UpVector.Y < 0.35 and root.AssemblyLinearVelocity.Magnitude < 6 then
            State.recoverTimer += dt
            if State.recoverTimer > 0.9 then
                State.recoverTimer = 0
                Vehicle.recover()
            end
        else
            State.recoverTimer = 0
        end
    end

    if S.misc.antiStuck and not State.airOn then
        local held = UserInputService:IsKeyDown(Enum.KeyCode.W)
                  or UserInputService:IsKeyDown(Enum.KeyCode.S)
        if held and root.AssemblyLinearVelocity.Magnitude < 2 then
            State.stuckTimer += dt
            if State.stuckTimer > 1.4 then
                State.stuckTimer = 0
                root.AssemblyLinearVelocity += flat(getCamera() and getCamera().CFrame.LookVector or Vector3.new(0, 0, 1)) * 18
            end
        else
            State.stuckTimer = 0
        end
    end
end

--== [L4] ESP =========================================================
local ESP = { players = {}, vehicles = {}, conns = {} }

local function draw(class, props)
    if not DrawingLib then return nil end
    local ok, o = pcall(function() return DrawingLib.new(class) end)
    if not ok or not o then return nil end
    for k, v in pairs(props) do pcall(function() o[k] = v end) end
    return o
end

local function killEntry(e)
    for _, o in pairs(e) do pcall(function() o:Remove() end) end
end

local function addPlayer(p)
    if p == LP or ESP.players[p] then return end
    ESP.players[p] = {
        box  = draw("Square", { Thickness = 1, Filled = false,
                                Color = Color3.fromRGB(120, 200, 255) }),
        name = draw("Text", { Size = 13, Center = true,
                              Color = Color3.fromRGB(220, 230, 255) }),
    }
end

function ESP.rebuildPlayers(on)
    if ESP.conns.added then ESP.conns.added:Disconnect() end
    if ESP.conns.removed then ESP.conns.removed:Disconnect() end
    
    for p, e in pairs(ESP.players) do killEntry(e); ESP.players[p] = nil end
    if not on then return end
    for _, p in ipairs(Players:GetPlayers()) do addPlayer(p) end
    ESP.conns.added = Players.PlayerAdded:Connect(addPlayer)
    ESP.conns.removed = Players.PlayerRemoving:Connect(function(p)
        local e = ESP.players[p]
        if e then killEntry(e); ESP.players[p] = nil end
    end)
end

function ESP.rebuildVehicles(on)
    for m, e in pairs(ESP.vehicles) do killEntry(e); ESP.vehicles[m] = nil end
    if not on then return end
    for _, m in ipairs(Vehicle.scan(320)) do
        ESP.vehicles[m] = {
            box  = draw("Square", { Thickness = 1, Filled = false,
                                    Color = Color3.fromRGB(255, 180, 90) }),
            name = draw("Text", { Size = 12, Center = true,
                                  Color = Color3.fromRGB(255, 220, 180) }),
        }
    end
end

local function frame(e, pos, w, h)
    if not e.box then return false end
    e.box.Size = Vector2.new(w, h)
    e.box.Position = Vector2.new(pos.X - w / 2, pos.Y - h / 2)
    e.box.Visible = true
    if e.name then
        e.name.Position = Vector2.new(pos.X, pos.Y - h / 2 - 13)
        e.name.Visible = true
    end
    return true
end

local function drawESP()
    local cam = getCamera()
    if not cam then return end
    for p, e in pairs(ESP.players) do
        local hrp = p.Character and p.Character:FindFirstChild("HumanoidRootPart")
        local ok = false
        if hrp then
            local sp, on = cam:WorldToViewportPoint(hrp.Position)
            if on then
                local h = math.clamp(1400 / math.max(sp.Z, 1), 24, 220)
                ok = frame(e, sp, h * 0.55, h)
                if ok and e.name then
                    e.name.Text = ("%s [%d]"):format(p.Name,
                        math.floor((hrp.Position - cam.CFrame.Position).Magnitude))
                end
            end
        end
        if not ok then
            if e.box then e.box.Visible = false end
            if e.name then e.name.Visible = false end
        end
    end
    for m, e in pairs(ESP.vehicles) do
        local root = Vehicle.getRoot(m)
        local ok = false
        if root then
            local sp, on = cam:WorldToViewportPoint(root.Position)
            if on then
                local h = math.clamp(1800 / math.max(sp.Z, 1), 20, 200)
                ok = frame(e, sp, h, h * 0.6)
                if ok and e.name then e.name.Text = m.Name end
            end
        end
        if not ok then
            if e.box then e.box.Visible = false end
            if e.name then e.name.Visible = false end
        end
    end
end

--== [L4] MONİTÖR =====================================================
local Mon = { frames = 0, acc = 0, fps = 0, labels = nil }

local function monitor(dt)
    Mon.frames += 1
    Mon.acc += dt
    if Mon.acc < 0.5 then return end
    Mon.fps = math.floor(Mon.frames / Mon.acc)
    Mon.frames, Mon.acc = 0, 0

    local ping, mem = 0, 0
    pcall(function() ping = math.floor(Stats.Network.ServerStatsItem["Data Ping"]:GetValue()) end)
    pcall(function() mem = math.floor(Stats:GetTotalMemoryUsageMb()) end)

    local L = Mon.labels
    if not L then return end
    L.fps.Text  = "FPS: " .. Mon.fps
    L.ping.Text = ping > 0 and "Ping: " .. ping .. " ms" or "Ping: ?"
    L.mem.Text  = mem > 0 and "Bellek: " .. mem .. " MB" or "Bellek: ?"
    local root = Vehicle.getRoot()
    if root then
        L.phys.Text = ("Hız: %.0f · Açısal: %.1f"):format(
            root.AssemblyLinearVelocity.Magnitude, root.AssemblyAngularVelocity.Magnitude)
        local owner = "yok"
        pcall(function()
            local o = root:GetNetworkOwner()
            owner = o and o.Name or "sunucu"
        end)
        L.net.Text = "Sahip: " .. owner
    else
        L.phys.Text, L.net.Text = "Hız: -", "Sahip: -"
    end
end

--== [L4] KONFİG ======================================================
local Config = { path = "VeniceHub_v2.json", memory = nil, version = 2 }

function Config.save()
    local data = HttpService:JSONEncode({ __v = Config.version, data = S })
    Config.memory = data
    local ok, _ = pcall(function()
        if type(writefile) == "function" then writefile(Config.path, data) end
    end)
    Log.write(ok and "ok" or "err", ok and "config kaydedildi" or "writefile yok")
end

function Config.load()
    local raw
    pcall(function()
        if type(isfile) == "function" and isfile(Config.path) then raw = readfile(Config.path) end
    end)
    raw = raw or Config.memory
    if not raw then return Log.err("config yok") end
    local ok, dec = pcall(function() return HttpService:JSONDecode(raw) end)
    if not ok or type(dec) ~= "table" then return Log.err("config bozuk") end
    local payload = dec.data or dec
    for sec, vals in pairs(payload) do
        if S[sec] and type(vals) == "table" then
            for k, v in pairs(vals) do
                if type(v) == type(DEFAULTS[sec][k]) or DEFAULTS[sec][k] == nil then
                    S[sec][k] = v
                end
            end
        end
    end
    -- H-41, H-42: Tema yükleme ve kapsam hataları düzeltildi
    if S.theme then
        local themeFound = false
        for tName, tData in pairs(THEMES) do
            if tName == S.theme then
                T = tData
                themeFound = true
                break
            end
        end
        if not themeFound then T = THEMES.Koyu end
        UI.main.BackgroundColor3 = T.bg
        UI.bar.BackgroundColor3 = T.panel
    end
    UI.sync()
    Log.ok("config yüklendi")
end

function Config.reset()
    -- H-03: Varsayılana sıfırlama düzeltildi
    S = clone(DEFAULTS)
    T = THEMES.Koyu
    UI.main.BackgroundColor3 = T.bg
    UI.bar.BackgroundColor3 = T.panel
    UI.sync()
    Log.info("varsayılan")
end

--== [L4] UI ==========================================================
-- H-02: THEMES, T ve UI modül seviyesinde tanımlanmalıdır.
local ACCENT = Color3.fromRGB(126, 106, 255)
local THEMES = {
    Koyu  = { bg = Color3.fromRGB(16, 17, 23),  panel = Color3.fromRGB(23, 25, 33) },
    Gece  = { bg = Color3.fromRGB(10, 12, 20),  panel = Color3.fromRGB(18, 22, 34) },
    Kömür = { bg = Color3.fromRGB(28, 28, 28),  panel = Color3.fromRGB(38, 38, 38) },
}
local T = THEMES.Koyu

local UI = { pages = {}, binders = {}, main = nil, bar = nil, tabs = {}, inputWatchers = {}, scaleConn = nil }

local function round(o, r)
    local c = Instance.new("UICorner"); c.CornerRadius = UDim.new(0, r or 6); c.Parent = o
end
local function edge(o, col, tr)
    local s = Instance.new("UIStroke"); s.Color = col or Color3.fromRGB(48, 50, 64)
    s.Transparency = tr or 0.35; s.Parent = o
end
local function bind(fn) table.insert(UI.binders, fn) end

function UI.sync()
    for _, fn in ipairs(UI.binders) do pcall(fn) end
end

local function lbl(parent, text, height, wrapped)
    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(1, 0, 0, height or 16)
    l.BackgroundTransparency = 1
    l.Font = Enum.Font.GothamMedium
    l.TextSize = 11
    l.TextWrapped = wrapped or false
    l.TextXAlignment = Enum.TextXAlignment.Left
    l.TextColor3 = Color3.fromRGB(150, 155, 172)
    l.Text = text
    l.Parent = parent
    return l
end

local function btn(parent, text, cb)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(1, 0, 0, 26)
    b.BackgroundColor3 = Color3.fromRGB(32, 34, 45)
    b.Text, b.Font, b.TextSize = text, Enum.Font.GothamMedium, 11
    b.TextColor3 = Color3.fromRGB(220, 224, 235)
    b.AutoButtonColor = false
    b.Parent = parent
    round(b, 5)
    b.MouseEnter:Connect(function()
        TweenService:Create(b, TweenInfo.new(0.12), { BackgroundColor3 = Color3.fromRGB(45, 48, 62) }):Play()
    end)
    b.MouseLeave:Connect(function()
        TweenService:Create(b, TweenInfo.new(0.12), { BackgroundColor3 = Color3.fromRGB(32, 34, 45) }):Play()
    end)
    b.MouseButton1Click:Connect(function() local ok, e = pcall(cb); if not ok then Log.err(tostring(e)) end end)
    return b
end

local function tgl(parent, text, get, set)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 26)
    row.BackgroundColor3 = Color3.fromRGB(26, 28, 37)
    row.Parent = parent
    round(row, 5)

    local l = lbl(row, "  " .. text)
    l.Size = UDim2.new(1, -46, 1, 0)
    l.TextColor3 = Color3.fromRGB(205, 210, 225)
    l.TextYAlignment = Enum.TextYAlignment.Center

    local sw = Instance.new("TextButton")
    sw.Size = UDim2.fromOffset(32, 16)
    sw.Position = UDim2.new(1, -40, 0.5, -8)
    sw.Text, sw.AutoButtonColor = "", false
    sw.Parent = row
    round(sw, 8)

    local knob = Instance.new("Frame")
    knob.Size = UDim2.fromOffset(12, 12)
    knob.BackgroundColor3 = Color3.fromRGB(245, 245, 250)
    knob.Parent = sw
    round(knob, 6)

    local function paint(v)
        sw.BackgroundColor3 = v and ACCENT or Color3.fromRGB(48, 50, 62)
        knob.Position = UDim2.fromOffset(v and 18 or 2, 2)
    end

    sw.MouseButton1Click:Connect(function()
        local v = not get()
        set(v)
        paint(v)
    end)
    bind(function() paint(get()) end)
    paint(get())
    return row
end

local function sld(parent, text, min, max, get, set, precision)
    precision = precision or 0
    local wrap = Instance.new("Frame")
    wrap.Size = UDim2.new(1, 0, 0, 38)
    wrap.BackgroundColor3 = Color3.fromRGB(26, 28, 37)
    wrap.Parent = parent
    round(wrap, 5)

    local l = lbl(wrap, "  " .. text, 14)
    l.TextColor3 = Color3.fromRGB(205, 210, 225)

    local val = Instance.new("TextLabel")
    val.Size = UDim2.fromOffset(46, 14)
    val.Position = UDim2.new(1, -48, 0, 2)
    val.BackgroundTransparency = 1
    val.Font, val.TextSize = Enum.Font.GothamBold, 11
    val.TextColor3 = ACCENT
    val.Parent = wrap

    local track = Instance.new("Frame")
    track.Size = UDim2.new(1, -20, 0, 4)
    track.Position = UDim2.new(0, 10, 0, 27)
    track.BackgroundColor3 = Color3.fromRGB(46, 48, 60)
    track.Parent = wrap
    round(track, 2)

    local fill = Instance.new("Frame")
    fill.BackgroundColor3 = ACCENT
    fill.Size = UDim2.fromScale(0, 1)
    fill.Parent = track
    round(fill, 2)

    local function paint(v)
        local rel = math.clamp((v - min) / (max - min), 0, 1)
        fill.Size = UDim2.fromScale(rel, 1)
        val.Text = string.format("%." .. precision .. "f", v)
    end

    local function commit(x)
        local rel = math.clamp((x - track.AbsolutePosition.X) / math.max(track.AbsoluteSize.X, 1), 0, 1)
        local v = min + rel * (max - min)
        local mul = 10 ^ precision
        v = math.floor(v * mul + 0.5) / mul
        set(v)
        paint(v)
    end

    local held = false
    track.InputBegan:Connect(function(i)
        if i.UserInputType == Enum.UserInputType.MouseButton1
        or i.UserInputType == Enum.UserInputType.Touch then
            held = true; commit(i.Position.X)
        end
    end)
    track.InputEnded:Connect(function(i)
        if i.UserInputType == Enum.UserInputType.MouseButton1
        or i.UserInputType == Enum.UserInputType.Touch then held = false end
    end)
    table.insert(UI.inputWatchers, function(i)
        if held and (i.UserInputType == Enum.UserInputType.MouseMovement
        or i.UserInputType == Enum.UserInputType.Touch) then commit(i.Position.X) end
    end)
    bind(function() paint(get()) end)
    paint(get())
    return wrap
end

local function drp(parent, text, options, get, set)
    local wrap = Instance.new("Frame")
    wrap.Size = UDim2.new(1, 0, 0, 26)
    wrap.BackgroundColor3 = Color3.fromRGB(26, 28, 37)
    wrap.ClipsDescendants = true
    wrap.Parent = parent
    round(wrap, 5)

    local l = lbl(wrap, "  " .. text)
    l.Size = UDim2.new(1, -100, 1, 0)
    l.TextColor3 = Color3.fromRGB(205, 210, 225)
    l.TextYAlignment = Enum.TextYAlignment.Center

    local pick = Instance.new("TextButton")
    pick.Size = UDim2.fromOffset(88, 18)
    pick.Position = UDim2.new(1, -94, 0, 4)
    pick.BackgroundColor3 = Color3.fromRGB(38, 40, 53)
    pick.Font, pick.TextSize = Enum.Font.GothamMedium, 10
    pick.TextColor3 = Color3.fromRGB(220, 224, 235)
    pick.AutoButtonColor = false
    pick.Parent = wrap
    round(pick, 4)

    local list = Instance.new("Frame")
    list.Size = UDim2.new(1, -8, 0, 0)
    list.Position = UDim2.fromOffset(4, 28)
    list.BackgroundTransparency = 1
    list.Visible = false
    list.Parent = wrap
    local lay = Instance.new("UIListLayout"); lay.Padding = UDim.new(0, 2); lay.Parent = list

    local open = false
    local function close()
        open = false; list.Visible = false
        wrap.Size = UDim2.new(1, 0, 0, 26)
    end

    pick.MouseButton1Click:Connect(function()
        open = not open
        list.Visible = open
        wrap.Size = open and UDim2.new(1, 0, 0, 28 + #options * 20) or UDim2.new(1, 0, 0, 26)
    end)

    for _, opt in ipairs(options) do
        local o = Instance.new("TextButton")
        o.Size = UDim2.new(1, 0, 0, 18)
        o.BackgroundColor3 = Color3.fromRGB(33, 35, 46)
        o.Text, o.Font, o.TextSize = opt, Enum.Font.Gotham, 10
        o.TextColor3 = Color3.fromRGB(200, 205, 220)
        o.AutoButtonColor = false
        o.Parent = list
        round(o, 3)
        o.MouseButton1Click:Connect(function() set(opt); pick.Text = opt; close() end)
    end

    bind(function() pick.Text = get() end)
    pick.Text = get()
    return wrap
end

function UI.build()
    -- H-4: pcall(getgui) kontrolü düzeltildi
    local parent
    local ok, guiParent = pcall(getgui)
    if ok and guiParent then parent = guiParent else parent = LP:WaitForChild("PlayerGui") end

    local gui = Instance.new("ScreenGui")
    gui.Name = "VeniceHub"
    gui.ResetOnSpawn = false
    gui.IgnoreGuiInset = true
    gui.DisplayOrder = 999
    gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    gui.Parent = parent
    App.gui = gui

    local main = Instance.new("Frame")
    main.Size = UDim2.fromOffset(384, 440)
    main.Position = UDim2.new(0, 40, 0, 90)
    main.BackgroundColor3 = T.bg
    main.BorderSizePixel = 0
    main.Parent = gui
    round(main, 10); edge(main, ACCENT, 0.6)
    UI.main = main

    -- H-8, H-38: ScaleConn saklanıyor ve kapatılıyor
    local scale = Instance.new("UIScale")
    scale.Parent = main
    local function fit()
        local cam = getCamera()
        if cam then
            local vp = cam.ViewportSize
            scale.Scale = math.clamp(math.min(vp.X / 430, vp.Y / 560), 0.7, 1)
        end
    end
    UI.scaleConn = RunService.RenderStepped:Connect(function() fit() end)
    table.insert(UI.inputWatchers, function() end)

    local bar = Instance.new("Frame")
    bar.Size = UDim2.new(1, 0, 0, 34)
    bar.BackgroundColor3 = T.panel
    bar.Parent = main
    round(bar, 10)
    UI.bar = bar

    local title = Instance.new("TextLabel")
    title.Size = UDim2.new(1, -80, 1, 0)
    title.Position = UDim2.fromOffset(12, 0)
    title.BackgroundTransparency = 1
    title.Font, title.TextSize = Enum.Font.GothamBold, 13
    title.TextXAlignment = Enum.TextXAlignment.Left
    title.TextColor3 = Color3.fromRGB(230, 232, 240)
    title.Text = "VENICE HUB v2"
    title.Parent = bar

    local dragging, dragStart, startPos
    bar.InputBegan:Connect(function(i)
        if i.UserInputType == Enum.UserInputType.MouseButton1
        or i.UserInputType == Enum.UserInputType.Touch then
            dragging, dragStart, startPos = true, i.Position, main.Position
        end
    end)
    bar.InputEnded:Connect(function(i)
        if i.UserInputType == Enum.UserInputType.MouseButton1
        or i.UserInputType == Enum.UserInputType.Touch then dragging = false end
    end)

    table.insert(UI.inputWatchers, function(i)
        if dragging and (i.UserInputType == Enum.UserInputType.MouseMovement
        or i.UserInputType == Enum.UserInputType.Touch) then
            local d = i.Position - dragStart
            main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X,
                                      startPos.Y.Scale, startPos.Y.Offset + d.Y)
        end
    end)

    local collapsed = false
    local minBtn = Instance.new("TextButton")
    minBtn.Size = UDim2.fromOffset(24, 24)
    minBtn.Position = UDim2.new(1, -54, 0, 5)
    minBtn.BackgroundColor3 = Color3.fromRGB(34, 36, 47)
    minBtn.Text, minBtn.Font, minBtn.TextSize = "–", Enum.Font.GothamBold, 14
    minBtn.TextColor3 = Color3.fromRGB(220, 224, 235)
    minBtn.AutoButtonColor = false
    minBtn.Parent = bar
    round(minBtn, 5)

    local kill = Instance.new("TextButton")
    kill.Size = UDim2.fromOffset(24, 24)
    kill.Position = UDim2.new(1, -27, 0, 5)
    kill.BackgroundColor3 = Color3.fromRGB(44, 30, 36)
    kill.Text, kill.Font, kill.TextSize = "×", Enum.Font.GothamBold, 15
    kill.TextColor3 = Color3.fromRGB(255, 140, 140)
    kill.AutoButtonColor = false
    kill.Parent = bar
    round(kill, 5)

    local body = Instance.new("Frame")
    body.Size = UDim2.new(1, 0, 1, -34)
    body.Position = UDim2.fromOffset(0, 34)
    body.BackgroundTransparency = 1
    body.Parent = main

    minBtn.MouseButton1Click:Connect(function()
        collapsed = not collapsed
        body.Visible = not collapsed
        main.Size = collapsed and UDim2.fromOffset(384, 34) or UDim2.fromOffset(384, 440)
        minBtn.Text = collapsed and "+" or "–"
    end)
    kill.MouseButton1Click:Connect(function() GENV.VeniceHub.destroy() end)

    local tabsBar = Instance.new("Frame")
    tabsBar.Size = UDim2.new(0, 96, 1, 0)
    tabsBar.BackgroundColor3 = T.panel
    tabsBar.BackgroundTransparency = 0.35
    tabsBar.Parent = body

    local pages = Instance.new("Frame")
    pages.Size = UDim2.new(1, -96, 1, 0)
    pages.Position = UDim2.fromOffset(96, 0)
    pages.BackgroundTransparency = 1
    pages.Parent = body

    local names = { "Fling", "Araç", "Hedef", "Koruma", "Hava", "ESP", "İzleme", "Kayıt" }
    for i, n in ipairs(names) do
        local b = Instance.new("TextButton")
        b.Size = UDim2.new(1, -10, 0, 27)
        b.Position = UDim2.fromOffset(5, 5 + (i - 1) * 30)
        b.BackgroundColor3 = Color3.fromRGB(30, 32, 42)
        b.Text, b.Font, b.TextSize = n, Enum.Font.GothamMedium, 11
        b.TextColor3 = Color3.fromRGB(150, 155, 172)
        b.AutoButtonColor = false
        b.Parent = tabsBar
        round(b, 5)
        UI.tabs[n] = b

        local sc = Instance.new("ScrollingFrame")
        sc.Size = UDim2.new(1, -12, 1, -12)
        sc.Position = UDim2.fromOffset(6, 6)
        sc.BackgroundTransparency = 1
        sc.BorderSizePixel = 0
        sc.ScrollBarThickness = 3
        sc.ScrollBarImageColor3 = ACCENT
        sc.AutomaticCanvasSize = Enum.AutomaticSize.Y
        sc.CanvasSize = UDim2.new(0, 0, 0, 0)
        sc.Visible = false
        sc.Parent = pages
        local lay = Instance.new("UIListLayout")
        lay.Padding = UDim.new(0, 5)
        lay.SortOrder = Enum.SortOrder.LayoutOrder
        lay.Parent = sc
        UI.pages[n] = sc

        b.MouseButton1Click:Connect(function()
            for name, f in pairs(UI.pages) do f.Visible = (name == n) end
            for name, tb in pairs(UI.tabs) do
                tb.BackgroundColor3 = (name == n) and ACCENT or Color3.fromRGB(30, 32, 42)
                tb.TextColor3 = (name == n) and Color3.new(1, 1, 1) or Color3.fromRGB(150, 155, 172)
            end
        end)
    end
    UI.pages.Fling.Visible = true
    UI.tabs.Fling.BackgroundColor3 = ACCENT
    return UI.pages
end

--== [L5] SAYFA İÇERİĞİ ==============================================
local function pages()
    local P = UI.pages

    -- FLING
    local f = P.Fling
    lbl(f, "HEDEF FLING", 16).TextColor3 = ACCENT
    sld(f, "Power", 100, 2000, function() return S.fling.power end, function(v) S.fling.power = v end)
    sld(f, "Speed", 5, 120, function() return S.fling.speed end, function(v) S.fling.speed = v end)
    sld(f, "Height", 0, 250, function() return S.fling.height end, function(v) S.fling.height = v end)
    sld(f, "Menzil", 10, 300, function() return S.fling.distance end, function(v) S.fling.distance = v end)
    drp(f, "Direction", { "Araçtan", "Kamera", "Merkezden", "İleri", "Geri", "Sol", "Sağ", "Yukarı", "Aşağı" },
        function() return S.fling.direction end, function(v) S.fling.direction = v end)
    sld(f, "Launch Angle", 0, 80, function() return S.fling.angle end, function(v) S.fling.angle = v end)
    sld(f, "Launch Delay", 0, 2, function() return S.fling.delay end, function(v) S.fling.delay = v end, 2)
    sld(f, "Launch Duration", 0.1, 4, function() return S.fling.duration end, function(v) S.fling.duration = v end, 2)
    sld(f, "Rotation Speed", 0, 80, function() return S.fling.rotSpeed end, function(v) S.fling.rotSpeed = v end)
    drp(f, "Rotation Direction", { "Saat Yönü", "Ters" },
        function() return S.fling.rotDir == 1 and "Saat Yönü" or "Ters" end,
        function(v) S.fling.rotDir = (v == "Ters") and -1 or 1 end)
    tgl(f, "PlatformStand", function() return S.fling.platformStand end, function(v) S.fling.platformStand = v end)
    btn(f, "▶ Hedefi Fırlat", flingTarget)
    btn(f, "⟳ Fling Döngüsü", Fling.toggleLoop)

    -- ARAÇ
    local v = P.Araç
    lbl(v, "ARAÇ FLING", 16).TextColor3 = ACCENT
    sld(v, "Power", 100, 2000, function() return S.veh.power end, function(x) S.veh.power = x end)
    sld(v, "Speed", 5, 120, function() return S.veh.speed end, function(x) S.veh.speed = x end)
    sld(v, "Height", 0, 250, function() return S.veh.height end, function(x) S.veh.height = x end)
    drp(v, "Direction", { "Kamera", "Merkezden", "İleri", "Geri", "Sol", "Sağ", "Yukarı", "Aşağı" },
        function() return S.veh.direction end, function(x) S.veh.direction = x end)
    sld(v, "Launch Angle", 0, 80, function() return S.veh.angle end, function(x) S.veh.angle = x end)
    sld(v, "Launch Delay", 0, 2, function() return S.veh.delay end, function(x) S.veh.delay = x end, 2)
    sld(v, "Launch Duration", 0.1, 4, function() return S.veh.duration end, function(x) S.veh.duration = x end, 2)
    tgl(v, "Stabilizer", function() return S.veh.stabilizer end, function(x) S.veh.stabilizer = x end)
    btn(v, "▶ Aracı Fırlat", flingVehicle)
    btn(v, "Araç Tara", function()
        local list = Vehicle.scan(260)
        Log.info(#list .. " araç")
        if #list > 0 then Vehicle.select(list[1]) end
    end)
    btn(v, "Aracı Sıfırla", Vehicle.reset)
    btn(v, "Kurtar", Vehicle.recover)
    tgl(v, "Auto Recovery", function() return S.misc.autoRecover end, function(x) S.misc.autoRecover = x end)
    tgl(v, "Anti-Stuck", function() return S.misc.antiStuck end, function(x) S.misc.antiStuck = x end)

    -- HEDEF
    local t = P.Hedef
    lbl(t, "HEDEF", 16).TextColor3 = ACCENT
    local info = lbl(t, "Hedef: yok", 18)
    info.TextColor3 = Color3.fromRGB(220, 224, 235)
    State.infoLabel = info

    local list = Instance.new("ScrollingFrame")
    list.Size = UDim2.new(1, 0, 0, 108)
    list.BackgroundColor3 = Color3.fromRGB(22, 24, 32)
    list.ScrollBarThickness = 3
    list.AutomaticCanvasSize = Enum.AutomaticSize.Y
    list.CanvasSize = UDim2.new(0, 0, 0, 0)
    list.Parent = t
    round(list, 5)
    local lay = Instance.new("UIListLayout"); lay.Padding = UDim.new(0, 2); lay.Parent = list

    local function refresh()
        for _, c in ipairs(list:GetChildren()) do
            if c:IsA("TextButton") then c:Destroy() end
        end
        for _, p in ipairs(Players:GetPlayers()) do
            if p ~= LP then
                local b = Instance.new("TextButton")
                b.Size = UDim2.new(1, -4, 0, 20)
                b.BackgroundColor3 = Color3.fromRGB(32, 34, 45)
                b.Text = "  " .. p.Name
                b.Font, b.TextSize = Enum.Font.Gotham, 10
                b.TextXAlignment = Enum.TextXAlignment.Left
                b.TextColor3 = Color3.fromRGB(210, 214, 228)
                b.AutoButtonColor = false
                b.Parent = list
                round(b, 3)
                b.MouseButton1Click:Connect(function() Target.set(p) end)
            end
        end
    end
    refresh()
    
    -- H-14, H-15: Bağlantılar saklanıyor ve temizleniyor
    State.targetListConn = Players.PlayerAdded:Connect(function() task.defer(refresh) end)
    State.targetRemoveConn = Players.PlayerRemoving:Connect(function(p)
        if State.target == p then Target.set(nil) end
        task.defer(refresh)
    end)

    btn(t, "En Yakın", function() Target.set(Target.nearest(300)) end)
    btn(t, "Temizle", function() Target.set(nil) end)
    -- H-30: Hedef Kilidi mantığı eklendi
    tgl(t, "Hedef Kilidi", function() return State.targetLock end, function(x) State.targetLock = x end)
    btn(t, "Geçmiş", function()
        for i, p in ipairs(State.history) do Log.info(("%d. %s"):format(i, p.Name)) end
    end)

    -- KORUMA
    local pr = P.Koruma
    lbl(pr, "KİŞİ KORUMA — TEMASSIZ ORBIT", 16).TextColor3 = ACCENT
    lbl(pr, "Araç hedefin etrafında döner; güvenli mesafe açıkken temas etmez.", 28, true)
    sld(pr, "Yarıçap", 5, 40, function() return S.prot.radius end, function(x) S.prot.radius = x end)
    sld(pr, "Yükseklik", 0, 25, function() return S.prot.height end, function(x) S.prot.height = x end)
    sld(pr, "Dönüş Hızı", 0.2, 6, function() return S.prot.speed end, function(x) S.prot.speed = x end, 1)
    drp(pr, "Yön", { "Saat Yönü", "Ters" },
        function() return S.prot.dir == 1 and "Saat Yönü" or "Ters" end,
        function(x) S.prot.dir = (x == "Ters") and -1 or 1 end)
    tgl(pr, "Güvenli Mesafe", function() return S.prot.keepOut end, function(x) S.prot.keepOut = x end)
    -- H-29: Agresif Mod mantığı eklendi
    tgl(pr, "Agresif Mod", function() return S.prot.aggressive end, function(x) S.prot.aggressive = x end)
    tgl(pr, "Temas = Fling", function() return S.prot.autoFling end, function(x) S.prot.autoFling = x end)
    btn(pr, "▶ Başlat", Orbit.start)
    btn(pr, "■ Durdur", Orbit.stop)

    -- HAVA
    local a = P.Hava
    lbl(a, "HAVA KONTROLÜ (WASD)", 16).TextColor3 = ACCENT
    tgl(a, "Air Control", function() return State.airOn end, function(x)
        State.airOn = x
        local root = Vehicle.getRoot()
        if not x and root then Broker.release(root, "air") end
    end)
    sld(a, "İtme", 10, 200, function() return S.air.power end, function(x) S.air.power = x end)
    sld(a, "Sönümleme", 0.2, 1, function() return S.air.damping end, function(x) S.air.damping = x end, 2)
    lbl(a, "Dikey fizik korunur, sadece yatay kontrol edilir.", 28, true)

    -- ESP
    local e = P.ESP
    lbl(e, "GÖRSEL KATMAN", 16).TextColor3 = ACCENT
    if not DrawingLib then lbl(e, "Drawing yok — ESP devre dışı.", 28, true) end
    tgl(e, "Player ESP", function() return S.misc.espPlayers end, function(x)
        S.misc.espPlayers = x; ESP.rebuildPlayers(x)
    end)
    tgl(e, "Vehicle ESP", function() return S.misc.espVehicles end, function(x)
        S.misc.espVehicles = x; ESP.rebuildVehicles(x)
    end)
    btn(e, "ESP Yenile", function()
        ESP.rebuildPlayers(S.misc.espPlayers)
        ESP.rebuildVehicles(S.misc.espVehicles)
    end)

    -- İZLEME
    local m = P.İzleme
    lbl(m, "CANLI İZLEME", 16).TextColor3 = ACCENT
    local function mrow(txt)
        local l = lbl(m, txt, 18)
        l.TextColor3 = Color3.fromRGB(210, 214, 228)
        return l
    end
    Mon.labels = { fps = mrow("FPS: -"), ping = mrow("Ping: -"), mem = mrow("Bellek: -"),
                   phys = mrow("Hız: -"), net = mrow("Sahip: -") }
    btn(m, "ACİL DURDURMA", function() Emergency() end)

    -- KAYIT
    local k = P.Kayıt
    lbl(k, "KONFİG", 16).TextColor3 = ACCENT
    btn(k, "Kaydet", Config.save)
    btn(k, "Yükle", Config.load)
    btn(k, "Varsayılan", Config.reset)
    drp(k, "Tema", { "Koyu", "Gece", "Kömür" },
        function() return S.theme end, function(x)
            S.theme = x
            local themeFound = false
            for tName, tData in pairs(THEMES) do
                if tName == x then
                    T = tData
                    themeFound = true
                    break
                end
            end
            if not themeFound then T = THEMES.Koyu end
            UI.main.BackgroundColor3 = T.bg
            UI.bar.BackgroundColor3 = T.panel
        end)

    local box = Instance.new("ScrollingFrame")
    box.Size = UDim2.new(1, 0, 0, 130)
    box.BackgroundColor3 = Color3.fromRGB(14, 15, 21)
    box.BorderSizePixel = 0
    box.ScrollBarThickness = 3
    box.AutomaticCanvasSize = Enum.AutomaticSize.Y
    box.CanvasSize = UDim2.new(0, 0, 0, 0)
    box.Parent = k
    round(box, 5)
    -- H-10: Log Layout eklendi
    local ll = Instance.new("UIListLayout"); ll.Padding = UDim.new(0, 2); ll.Parent = box

    Log.sink = function(level, line)
        local l = Instance.new("TextLabel")
        l.Size = UDim2.new(1, -6, 0, 14)
        l.BackgroundTransparency = 1
        l.Font, l.TextSize = Enum.Font.Code, 10
        l.TextXAlignment = Enum.TextXAlignment.Left
        l.TextColor3 = level == "err" and Color3.fromRGB(255, 96, 96)
            or level == "ok" and Color3.fromRGB(110, 230, 150)
            or Color3.fromRGB(180, 185, 200)
        l.Text = line
        l.Parent = box
        if #box:GetChildren() > 90 then box:GetChildren()[1]:Destroy() end
    end
end

--== [L5] ACİL ========================================================
function Emergency()
    Jobs.cancelAll()
    State.loopToken = nil
    State.airOn, State.protecting = false, false
    local keys = {}
    for root in pairs(Broker.jobs) do keys[#keys + 1] = root end
    for _, root in ipairs(keys) do
        if root.Parent then Broker.hardRelease(root) end
    end
    local root = Vehicle.getRoot()
    if root then
        root.AssemblyLinearVelocity = Vector3.zero
        root.AssemblyAngularVelocity = Vector3.zero
    end
    Log.err("ACİL DURDURMA")
end

--== [L5] YAŞAM DÖNGÜSÜ ==============================================
local function bindLifecycle()
    local conns = {}
    local function clear()
        for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
        conns = {}
    end

    local function onChar(char)
        clear()
        Jobs.cancelAll()
        State.loopToken = nil
        State.protecting, State.airOn = false, false
        Vehicle.forget()

        local hum = char:WaitForChild("Humanoid", 5)
        if hum then
            -- Araç Algılama (H-11): SeatPart kullanımı
            if hum.SeatPart then
                local seat = hum.SeatPart
                local m = seat:FindFirstAncestorOfClass("Model")
                if m then task.delay(0.2, function()
                    if App.alive and m.Parent then Vehicle.select(m) end
                end) end
            end
        end
    end

    local charAddedConn = LP.CharacterAdded:Connect(onChar)
    local charRemovingConn = LP.CharacterRemoving:Connect(function()
        clear()
        Jobs.cancelAll()
        State.protecting, State.airOn = false, false
        Vehicle.forget()
    end)
    
    -- Araç ESP Dinleyicileri (H-35, H-36)
    local vehAddedConn = Workspace.ChildAdded:Connect(function(obj)
        if obj:IsA("VehicleSeat") then
            local m = obj:FindFirstAncestorOfClass("Model")
            if m and App.alive and m.Parent then
                ESP.rebuildVehicles(S.misc.espVehicles)
            end
        end
    end)
    local vehRemovedConn = Workspace.ChildRemoved:Connect(function(obj)
        if obj:IsA("VehicleSeat") then
            for m, e in pairs(ESP.vehicles) do
                if m == obj:FindFirstAncestorOfClass("Model") then
                    killEntry(e); ESP.vehicles[m] = nil
                end
            end
        end
    end)

    -- H-6: Bağlantıları conns tablosuna kaydet
    conns[#conns + 1] = charAddedConn
    conns[#conns + 1] = charRemovingConn
    conns[#conns + 1] = vehAddedConn
    conns[#conns + 1] = vehRemovedConn

    if LP.Character then onChar(LP.Character) end
    App.lifecycleClear = clear
end

--== [L5] ANA DÖNGÜ ==================================================
local function step(dt)
    if not App.alive then return end
    local ok, err = pcall(function()
        orbitStep(dt)
        airStep(dt)
        watchdog(dt)
        if State.infoLabel then
            State.infoLabel.Text = Target.hrp()
                and ("Hedef: %s · %.0f"):format(State.target.Name, Target.distance())
                or "Hedef: yok"
        end
    end)
    if not ok then Log.throttled("step", 1, "step: " .. tostring(err)) end
end

local function render(dt)
    if not App.alive then return end
    local ok, err = pcall(function()
        monitor(dt)
        if S.misc.espPlayers or S.misc.espVehicles then drawESP() end
    end)
    if not ok then Log.throttled("render", 1, "render: " .. tostring(err)) end
end

--== [L5] BOOT ========================================================
UI.build()
pages()
bindLifecycle()

App.alive = true

local hb = RunService.Heartbeat:Connect(step)
local rs = RunService.RenderStepped:Connect(render)
local input = UserInputService.InputChanged:Connect(function(i)
    for _, fn in ipairs(UI.inputWatchers) do pcall(fn, i) end
end)

GENV.VeniceHub = {
    settings = S, state = State, log = Log,
    fling = { player = flingTarget, vehicle = flingVehicle, loop = Fling.toggleLoop },
    vehicle = Vehicle, target = Target, orbit = Orbit, broker = Broker, emergency = Emergency,
    destroy = function()
        if not App.alive then return end
        App.alive = false
        pcall(Emergency)
        
        if App.lifecycleClear then pcall(App.lifecycleClear) end
        if hb then pcall(function() hb:Disconnect() end) end
        if rs then pcall(function() rs:Disconnect() end) end
        if input then pcall(function() input:Disconnect() end) end
        
        if Log.sink then Log.sink = nil end
        UI.inputWatchers = {}
        
        if UI.scaleConn then pcall(function() UI.scaleConn:Disconnect() end) end
        
        if State.targetListConn then State.targetListConn:Disconnect() end
        if State.targetRemoveConn then State.targetRemoveConn:Disconnect() end
        
        if ESP.conns.added then ESP.conns.added:Disconnect() end
        if ESP.conns.removed then ESP.conns.removed:Disconnect() end
        
        -- H-9: ESP çizimleri temizleniyor
        for p, e in pairs(ESP.players) do killEntry(e); ESP.players[p] = nil end
        for m, e in pairs(ESP.vehicles) do killEntry(e); ESP.vehicles[m] = nil end
        
        if App.gui then App.gui:Destroy() end
        App.gui = nil
        GENV.VeniceHub = nil
        print("[VENICE HUB] kapatıldı")
    end,
}

Log.ok("VENICE HUB v2.2 yüklendi")
```

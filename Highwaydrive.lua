_G.DriveWaitForRoad = math.huge -- waits for the car to be parked for as long as it takes
_G.DriveSeconds = math.huge -- drives until Q is pressed; a number here stops it after that many seconds
_G.DriveMaxSpeed = 460
_G.DriveBoost = "engine"

-- kept so that every switch-on starts with the same settings
local SETTINGS = { DriveWaitForRoad = _G.DriveWaitForRoad, DriveSeconds = _G.DriveSeconds,
    DriveMaxSpeed = _G.DriveMaxSpeed, DriveBoost = _G.DriveBoost }

-- what takes seconds to find (lanes, chassis settings), looked up while the driver is off and kept for every switch-on
local PREPARED = {}

-- with onlyPrepare it does those lookups and nothing else
local function startDrive(finished, onlyPrepare)
local askedAt = tick()
for name, value in pairs(SETTINGS) do
    _G[name] = value
end
-- Highway driver: drives the real car through the chassis mouse-drive mode. On and off: Q.
-- Sit in the car on the highway facing along the traffic, with the Roblox window focused.
local CFG = {
    maxSpeed = 350, -- studs/s; held all the time; about the fastest this car reached when driven by hand
    planSeconds = 2.2, -- how far ahead the path is planned
    switchSeconds = 0.5, -- one smooth move between the middle lane and a line
    switchCost = 0.05, -- small penalty so it does not move without a reason
    leftReach = 14.5, -- scoring reach from the driver seat (measured about 15 left, 17 right)
    rightReach = 16.5,
    driveSeconds = 1800, -- total driving time, then park; Q stops earlier
    restartDelay = 7, -- seconds parked after a failed drive
    maxFailures = 5, -- give up after this many short drives in a row
    parkBrake = 150, -- studs/s^2 when finishing
    log = "drive_setup_log.txt",

    accel = 200, -- studs/s^2
    brake = 450,
    lateralGain = 5,
    maxLateralSpeed = 45,
    margin = 0.1, -- studs kept beyond the measured crash boxes
    startMaxOffset = 35, -- studs from the middle lane to allow starting
    trace = "drive_path_trace.txt",
    traceTicks = 250, -- last few seconds, written when a run ends
    maxOffset = 38,
    activitySeconds = 10, -- harmless mouse nudge + F13 tap, so the game does not treat the player as idle; 0 = off
}

local dryRun = _G.DriveDryRun == true
_G.DriveDryRun = nil
local runId = (_G.DriveRun or 0) + 1
_G.DriveRun = runId

local Players = game:GetService("Players")
local Workspace = game:GetService("Workspace")
local lp = Players.LocalPlayer

---------------- lane geometry from game memory ----------------

-- Luau table layout, measured with 10_probe_array.lua on the client of 2026-12-29 (place 137228775845999).
-- A Roblox update can move these; the length check below then refuses to drive.
local TABLE_ARRAY_SIZE = 0x08 -- int, number of array slots
local TABLE_ARRAY_POINTER = 0x28 -- pointer to the slots
local SLOT_BYTES = 16 -- x, y, z floats, then the type tag
local TAG_VECTOR = 4

local function readValue(kind, address)
    local ok, value = pcall(memory_read, kind, address)
    if ok and type(value) == "number" then
        return value
    end
end

local function distance3(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2)
end

local function readWaypoints(tablePointer)
    local count = readValue("int", tablePointer + TABLE_ARRAY_SIZE)
    local array = readValue("uintptr", tablePointer + TABLE_ARRAY_POINTER)
    if not count or count < 10 or count > 20000 or not array or array < 0x10000 then
        return nil
    end
    local points, sum = {}, 0
    for i = 0, count - 1 do
        local address = array + SLOT_BYTES * i
        if readValue("int", address + 12) ~= TAG_VECTOR then
            return nil
        end
        local point = { x = readValue("float", address), y = readValue("float", address + 4), z = readValue("float", address + 8) }
        if not (point.x and point.y and point.z and math.abs(point.x) < 2e5 and math.abs(point.z) < 2e5) then
            return nil
        end
        if points[i] then
            sum = sum + distance3(points[i], point)
        end
        points[i + 1] = point
    end
    return points, sum
end

local function readLanes()
    local totals = {}
    for _, entry in ipairs(findgc("Waypoints", { TotalLength = "number" })) do
        local value = entry.key == "TotalLength" and tonumber(entry.value)
        if value and value > 1000 then
            totals[#totals + 1] = value
        end
    end
    task.wait()
    local slots = {}
    for _, entry in ipairs(findgc("TotalLength", { Waypoints = "table" })) do
        if entry.key == "Waypoints" and tonumber(entry.vtt) == 6 then
            slots[#slots + 1] = entry.addr
        end
    end
    task.wait()
    print("LANES lengths found", #totals, "tables found", #slots)

    local lanes, used = {}, {}
    for _, slot in ipairs(slots) do
        local tablePointer = readValue("uintptr", slot)
        local points, sum
        if tablePointer and tablePointer > 0x10000 then
            points, sum = readWaypoints(tablePointer)
        end
        for _, lane in ipairs(lanes) do
            if points and math.abs(lane.length - sum) < 1 then
                points, sum = nil, -1 -- already have this one
            end
        end
        if points then
            -- the points must add up to a length the game itself stored for a lane
            for index, total in ipairs(totals) do
                if not used[index] and math.abs(sum - total) <= total * 0.002 then
                    used[index] = true
                    print("LANE ok: points", #points, "length", math.floor(sum), "expected", math.floor(total))
                    lanes[#lanes + 1] = { points = points, length = sum }
                    break
                end
            end
        elseif sum ~= -1 then
            print("LANE table unreadable")
        end
        task.wait()
    end
    if #lanes == 2 and #lanes[1].points == #lanes[2].points then
        local a, b = lanes[1].points, lanes[2].points
        local points, sum, nearest, farthest = {}, 0, math.huge, 0
        for i, p in ipairs(a) do
            local q = b[i]
            points[i] = { x = (p.x + q.x) / 2, y = (p.y + q.y) / 2, z = (p.z + q.z) / 2 }
            local d = distance3(p, q)
            nearest, farthest = math.min(nearest, d), math.max(farthest, d)
            if i > 1 then
                sum = sum + distance3(points[i - 1], points[i])
            end
        end
        -- the outer two are never closer than 23.8 studs (41 at the sharpest kink); neighbours are about half that
        if nearest > 20 and farthest < 50 then
            print("LANE middle taken from between the outer two: length", math.floor(sum))
            lanes[#lanes + 1] = { points = points, length = sum }
        elseif nearest > 6 and farthest < 30 then
            -- now and then the game holds one lane twice and an outer one not at all. The two found are then the
            -- middle and one outer: mirror one across the other, and the copy that has traffic on it is the missing lane
            local folder = game:GetService("Workspace"):FindFirstChild("TrafficFolder")
            local cars = {}
            for _, model in ipairs(folder and folder:GetChildren() or {}) do
                local box = model:FindFirstChild("CoreHitbox")
                if box then
                    cars[#cars + 1] = box.Position
                end
            end
            local function onLine(line, p)
                for i = 1, #line - 1 do
                    local u, v = line[i], line[i + 1]
                    local dx, dz = v.x - u.x, v.z - u.z
                    local t = math.clamp(((p.X - u.x) * dx + (p.Z - u.z) * dz) / math.max(dx * dx + dz * dz, 0.001), 0, 1)
                    if (p.X - u.x - dx * t) ^ 2 + (p.Z - u.z - dz * t) ^ 2 < 16 then
                        return true
                    end
                end
                return false
            end
            local best, missing = 1, nil -- one car could be chance
            for _, pair in ipairs({ { a, b }, { b, a } }) do
                local line, length = {}, 0
                for i, p in ipairs(pair[1]) do
                    local q = pair[2][i]
                    line[i] = { x = 2 * p.x - q.x, y = p.y, z = 2 * p.z - q.z }
                    if i > 1 then
                        length = length + distance3(line[i - 1], line[i])
                    end
                end
                local on = 0
                for _, p in ipairs(cars) do
                    if onLine(line, p) then
                        on = on + 1
                    end
                end
                if on > best then
                    best, missing = on, { points = line, length = length }
                end
            end
            if missing then
                print("LANE third one rebuilt from the other two; traffic cars on it:", best)
                lanes[#lanes + 1] = missing
            else
                print("LANE two found and no traffic near to tell which is the middle")
            end
        else
            print("LANE two found, but they are not the outer pair", math.floor(nearest), math.floor(farthest))
        end
    end
    return lanes
end
---------------- path math ----------------

local function buildPath(points)
    local first, last = points[1], points[#points]
    local loop = math.sqrt((first.x - last.x) ^ 2 + (first.z - last.z) ^ 2) < 400
    if loop and distance3(first, last) > 1 then
        points[#points + 1] = { x = first.x, y = first.y, z = first.z }
    end
    local s = { 0 }
    for i = 2, #points do
        local a, b = points[i - 1], points[i]
        s[i] = s[i - 1] + math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2)
    end
    return { points = points, s = s, length = s[#points], loop = loop, segments = #points - 1 }
end

-- right of travel for direction (dx, dz) is (-dz, dx)
local function project(path, x, y, z, from, count)
    local best
    for k = 0, math.min(count, path.segments) - 1 do
        local i = from + k
        if path.loop then
            i = (i - 1) % path.segments + 1
        end
        if i >= 1 and i <= path.segments then
            local a, b = path.points[i], path.points[i + 1]
            local dx, dz = b.x - a.x, b.z - a.z
            local lengthSq = dx * dx + dz * dz
            if lengthSq > 0.01 then
                local t = math.clamp(((x - a.x) * dx + (z - a.z) * dz) / lengthSq, 0, 1)
                local px, pz = a.x + dx * t, a.z + dz * t
                local distance = math.sqrt((x - px) ^ 2 + (z - pz) ^ 2)
                local roadY = a.y + (b.y - a.y) * t
                if math.abs(roadY - y) < 30 and (not best or distance < best.distance) then
                    local length = math.sqrt(lengthSq)
                    best = {
                        index = i,
                        s = path.s[i] + t * length,
                        offset = ((x - px) * -dz + (z - pz) * dx) / length,
                        distance = distance,
                        y = roadY,
                        dirX = dx / length,
                        dirZ = dz / length,
                        slope = (b.y - a.y) / length,
                    }
                end
            end
        end
    end
    return best
end

local function segmentAt(path, s)
    if path.loop then
        s = s % path.length
    else
        s = math.clamp(s, 0, path.length)
    end
    local low, high = 1, path.segments
    while low < high do
        local mid = math.floor((low + high + 1) / 2)
        if path.s[mid] <= s then
            low = mid
        else
            high = mid - 1
        end
    end
    local a, b = path.points[low], path.points[low + 1]
    local length = math.max(path.s[low + 1] - path.s[low], 0.001)
    return (b.x - a.x) / length, (b.z - a.z) / length
end

local function aheadDistance(path, fromS, toS)
    local ds = toS - fromS
    if path.loop then
        ds = (ds + path.length / 2) % path.length - path.length / 2
    end
    return ds
end

---------------- car ----------------

local function findCar()
    local prefix = lp.Name .. "_"
    for _, model in ipairs(Workspace:GetChildren()) do
        if model.ClassName == "Model" and string.sub(model.Name, 1, #prefix) == prefix then
            local seat = model:FindFirstChild("DriveSeat")
            local body = model:FindFirstChild("Body")
            local weight = body and body:FindFirstChild("#Weight")
            if seat and weight then
                return { model = model, body = body, seat = seat, weight = weight }
            end
        end
    end
end

-- crash box edges relative to the seat, read from the car itself
local function measureCar(car)
    local function edge(name, axis)
        local part = car.body:FindFirstChild(name)
        if not part then
            return nil
        end
        local d, cf = part.Position - car.seat.Position, car.seat.CFrame
        return d:Dot(axis == "right" and cf.RightVector or cf.LookVector)
    end
    local left, right = edge("TrafficCollisionLeft", "right"), edge("TrafficCollisionRight", "right")
    local front, rear = edge("TrafficCollisionFront", "forward"), edge("TrafficCollisionRear", "forward")
    if not (left and right and front and rear) then
        return nil
    end
    return { centre = (left + right) / 2, half = (right - left) / 2 + 0.21, front = front + 0.25, rear = rear - 0.25 }
end

---------------- motion: direct writes to the root part's primitive ----------------

-- measured with 11_probe_spin.lua on the client of 2026-12-29; a Roblox update can move these
local PART_PRIMITIVE = 0x178 -- part instance -> primitive
local PRIM_LINEAR = 0xE0 -- three floats
local PRIM_ANGULAR = 0xEC -- three floats

local function writeVector(address, x, y, z)
    memory_write("float", address, x)
    memory_write("float", address + 4, y)
    memory_write("float", address + 8, z)
end

-- returns the primitive only if a value written there reads back through the normal property
local function openPrimitive(part)
    local primitive = readValue("uintptr", part.Address + PART_PRIMITIVE)
    if not primitive or primitive < 0x10000 then
        return nil
    end
    for attempt = 1, 8 do -- a settling car can change its velocity between the write and the read
        part.AssemblyLinearVelocity = Vector3.new(3, 0, 2)
        local x, z = readValue("float", primitive + PRIM_LINEAR), readValue("float", primitive + PRIM_LINEAR + 8)
        part.AssemblyLinearVelocity = Vector3.new(0, 0, 0)
        if x and z and math.abs(x - 3) < 1.5 and math.abs(z - 2) < 1.5 then
            return primitive
        end
        print("MEMORY check retry", attempt, tostring(x), tostring(z))
        task.wait(0.25)
    end
end

---------------- obstacles: AI traffic and other players' cars ----------------

local travel = 1 -- 1 with the traffic, -1 against it
local tracked = {} -- keyed by Address
local function refreshObstacles()
    local current = {}
    local function add(part, defaultSpeed, halfWidth, halfLength)
        local entry = tracked[part.Address] or { speed = defaultSpeed }
        entry.part, entry.halfWidth, entry.halfLength = part, halfWidth, halfLength
        current[part.Address] = entry
    end
    local folder = Workspace:FindFirstChild("TrafficFolder")
    for _, model in ipairs(folder and folder:GetChildren() or {}) do
        local hitbox = model:FindFirstChild("CoreHitbox")
        if hitbox then
            local size = hitbox.Size
            add(hitbox, 91 * travel, size.X / 2, size.Z / 2)
        end
    end
    for _, model in ipairs(Workspace:GetChildren()) do
        if model.ClassName == "Model" and string.find(model.Name, "_") and string.sub(model.Name, 1, #lp.Name + 1) ~= lp.Name .. "_" then
            local seat = model:FindFirstChild("DriveSeat")
            if seat then
                add(seat, 0, 5, 10)
            end
        end
    end
    tracked = current
end

local function collectObstacles(path, own, now)
    local list = {}
    for _, entry in pairs(tracked) do
        local position = entry.part.Position
        local hit = project(path, position.X, position.Y, position.Z, own.index - 8, 64)
        if hit and hit.distance < 30 then
            if not entry.time then
                entry.s, entry.time = hit.s, now
            elseif now - entry.time >= 0.2 then
                local measured = aheadDistance(path, entry.s, hit.s) / (now - entry.time)
                if math.abs(measured) < 500 then
                    entry.speed = entry.speed * 0.5 + measured * 0.5
                end
                entry.s, entry.time = hit.s, now
            end
            local ds = aheadDistance(path, own.s, hit.s)
            if ds > -80 and ds < 1100 then
                list[#list + 1] = { index = hit.index, address = entry.part.Address, ds = ds, offset = hit.offset, speed = entry.speed, halfWidth = entry.halfWidth, halfLength = entry.halfLength }
            end
        end
    end
    return list
end

-- nearest obstacle in the way of a car centred at `line` (studs right of the middle lane)
local function blocker(obstacles, car, line, speed)
    local worst
    for _, o in ipairs(obstacles) do
        if math.abs(o.offset - line) < car.half + o.halfWidth + CFG.margin then
            local closing = speed - o.speed
            local reach = car.front + o.halfLength + math.max(30, closing)
            if o.ds > car.rear - o.halfLength and o.ds < reach and (not worst or o.ds < worst.ds) then
                worst = o
            end
        end
    end
    return worst
end

---------------- pathfinder: simulate whole steering moves and take the best one ----------------
-- A move is "drift towards x1 for T1 seconds, then towards x2". Every move is played forward with the same
-- sideways behaviour the controller produces, against every car in sight. Braking is not part of a move: it
-- is left for the case where each move, even a hard swerve, still ends in a car.
local AI = {
    thinCost = 120, -- against a move through a thin gap
    touchCost = 400, -- against staying pressed to a car alongside
    urgency = 1.6, -- how much more a close pass soon counts than one later
    steady = 1.8, steadyLater = 1, -- against changing its mind
    effortNow = 0.1, effortTurn = 0.6, effortEnd = 0.4, -- against moving about
    pad = 1.5, padReach = 150, padMax = 3, -- extra length given to cars, more the further away they are
    bendMargin = 0, bendNow = 0, -- extra room in a bend (1 = a medium one), where the car strays twice as far
    marginGrow = 0, -- extra room per second of looking ahead: the further off, the less certain
    pull = 0, -- 1 = expect the car to gain speed on the throttle as measured below, 0 = constant speed
    farCost = 0, farSteps = 20, farChange = 8, -- lanes that get blocked after the moves end: cost, tenths of a second looked at, and taken by a lane change
    easeMax = 0, easeTries = 2, easeWithin = 2.5, -- slow down early: by at most this much (studs/s), when a contact is this near
    easeFirst = 0, -- 1 = slow down rather than swerve hard
    brakeForce = 170, -- studs/s2, measured
    cap = 460, lanes = false, searches = 0, -- filled in while driving
    third = 0, -- when every two-part move meets a car: how many of the longest ones to try a third part on
    crowd = 0, crowdReach = 500, -- new habit: prefer ending up where fewer cars are far ahead (0 = off)
    dt = 0.1, steps = 24, -- 2.4 s ahead
    -- the car, fitted from the trace of the 216 s run of 2026-12-30 (fit_delay.ps1, sim_predict.ps1): a command
    -- does nothing for one time step, then the car takes it up at this rate (fit_predict.ps1: the pathfinder's model replayed
    -- against the 600 s run; with the earlier values it was over 1.5 studs too hopeful 28% of the time)
    follow = 0.7, strength = 1.0,
    lag = 0.15, -- the controller's own idea of how late the car is
    lead = 0.15, -- the controller steers for where the car will be this much later
    edge = 12.5, -- body centre further from the middle lane than this is in the barrier
    margin = 0.8, -- beyond the two crash boxes: the car is only this predictable
    wideMargin = 0.4, -- for a wide car (the SCV Arat): at 0.8 no room was left between cars in neighbouring lanes
    reward = 0, -- bonus for passing right beside a car. It pulled the car back towards traffic, and passes count anyway
    commit = true, -- once moving one way, finish that move while it stays clear (no left, right, left)
    hold = 600, -- when every move meets a car: how much later the contact must come to be worth changing sides
    comfort = 4.5, -- extra gap wanted when there is room
    tight = 1.3, -- a gap this thin is only for when there is no other way: the car does not track that finely
    switches = { 2, 4, 9, 15 }, -- T1 in steps
    firstStep = 1.5, secondStep = 3, reach = 12, -- x1 and x2 candidates
    leftReach = 14, rightReach = 16, -- scoring reach from the driver seat
    -- kp and ka settle without swaying on the simulated car, also when it turns half as hard again (sim_steer.ps1)
    calm = { kp = 2.5, ka = 5, vmax = 26, amax = 110, seen = 16 }, -- seen: sideways speed the upgraded RTREE really shows (fit_predict.ps1, 2026-12-31)
    hard = { kp = 3, ka = 5, vmax = 32, amax = 180, seen = 22 }, -- only when the calm moves all meet a car
}

-- studs/s2 on full throttle at each speed, measured on the 439 s run of 2026-12-31
local PULL = { { 0, 60 }, { 100, 75 }, { 150, 60 }, { 225, 46 }, { 275, 37 }, { 325, 29 }, { 375, 22 }, { 425, 15 }, { 460, 11 }, { 480, 0 } }
local function pullAt(v)
    for i = 2, #PULL do
        local a, b = PULL[i - 1], PULL[i]
        if v <= b[1] then
            return a[2] + (b[2] - a[2]) * (v - a[1]) / (b[1] - a[1])
        end
    end
    return 0
end

-- studs covered by the end of each time step: first slowing by `drop`, then on the throttle
local function rideOf(speed, drop, steps)
    local dt, v, d, low = AI.dt, speed, 0, speed - drop
    local out, slowing = { [0] = 0 }, drop > 0
    for k = 1, steps do
        local was = v
        if slowing then
            v = v - AI.brakeForce * dt
            if v <= low then
                v, slowing = low, false
            end
        elseif v < AI.cap then
            v = math.min(v + pullAt(v) * AI.pull * dt, AI.cap)
        end
        d = d + (was + v) / 2 * dt
        out[k] = d
    end
    return out
end

-- what waits in each lane after the moves end: for every lane, the share of that time it cannot be driven through,
-- changing lanes on the way where there is room
local FAR_LANES = { -12.5, 0, 12.5 }
local function lanesAhead(obstacles, car, ride, first, last)
    local dt, change = AI.dt, AI.farChange
    local taken = { {}, {}, {} }
    for _, o in ipairs(obstacles) do
        local lane = o.offset < -6.25 and 1 or o.offset > 6.25 and 3 or 2
        local front, rear = car.front + o.halfLength + 6, car.rear - o.halfLength - 6
        for k = first, last do
            local at = o.ds + o.speed * k * dt - ride[k]
            if at < rear then
                break
            elseif at < front then
                taken[lane][k] = true
            end
        end
    end
    local reach = { {}, {}, {} }
    local half = math.floor(change / 2)
    for k = last, first, -1 do
        for lane = 1, 3 do
            local far = k
            if not taken[lane][k] then
                far = k == last and last or reach[lane][k + 1]
                for other = lane - 1, lane + 1, 2 do
                    if far < last and taken[other] then
                        local open = true
                        for j = k, math.min(k + change, last) do
                            if (j <= k + half and taken[lane][j]) or (j >= k + half - 1 and taken[other][j]) then
                                open = false
                                break
                            end
                        end
                        if open then
                            far = math.max(far, k + change >= last and last or reach[other][k + change])
                        end
                    end
                end
            end
            reach[lane][k] = far
        end
    end
    local out = {}
    for lane = 1, 3 do
        out[lane] = AI.farCost * (last - reach[lane][first]) / (last - first)
    end
    return out
end

-- which cars are alongside during each time step, given how fast each one is being closed on
local function buildSteps(obstacles, car, speed, passed, body, ride)
    local dt, steps = AI.dt, AI.steps
    local active, scores = {}, {}
    for k = 1, steps do
        active[k], scores[k] = {}, {}
    end
    for _, o in ipairs(obstacles) do
        local closing = speed - o.speed
        local front, rear = car.front + o.halfLength, car.rear - o.halfLength
        local from, to
        if ride then
            local pad = AI.pad + math.min(math.abs(o.ds) / AI.padReach, AI.padMax)
            local first, last
            local was = o.ds
            for k = 1, steps do
                local is = o.ds + o.speed * k * dt - ride[k]
                if math.min(was, is) < front + pad and math.max(was, is) > rear - pad then
                    first, last = first or k, k
                elseif first then
                    break
                end
                was = is
            end
            if first then
                from, to = (first - 0.9) * dt, (last - 0.9) * dt
            end
        elseif math.abs(closing) < 1 then
            if o.ds > rear - 1 and o.ds < front + 1 then
                from, to = 0, steps * dt
            end
        else
            -- a little longer than the boxes, more so further ahead where positions are less certain
            local pad = AI.pad + math.min(math.abs(o.ds) / AI.padReach, AI.padMax)
            local a, b = (o.ds - front - pad) / closing, (o.ds - rear + pad) / closing
            from, to = math.min(a, b), math.max(a, b)
        end
        if from and to > 0 and from < steps * dt then
            -- a car already alongside is measured by the boxes alone: with the margin, a close pass looked like a
            -- crash that had already happened, and the car fled from it into the next lane
            local alongside = o.ds > rear and o.ds < front
            local need = car.half + o.halfWidth + (alongside and -0.1 or car.half > 4 and AI.wideMargin or AI.margin) + (alongside and 0 or AI.bendMargin * AI.bendNow)
            for k = math.max(math.floor(from / dt) + 1, 1), math.min(math.floor(to / dt) + 1, steps) do
                local row = active[k]
                -- touching it already: every move would count as the same instant hit (and the brake would hold
                -- the car beside it), so it only costs, the more the deeper and longer, and getting away wins
                row[#row + 1] = { offset = o.offset, need = need + (alongside and 0 or AI.marginGrow * math.min(k * dt, 1.5)), touching = alongside and math.abs(body - o.offset) < need }
            end
        end
        if o.halfWidth < 2.5 and not passed[o.address] and closing > 30 and o.ds > 0 then
            local k = math.floor(o.ds / closing / dt) + 1
            if k <= steps then
                scores[k][#scores[k] + 1] = o.offset
            end
        end
    end
    return active, scores
end

-- the sideways push the controller asks for, to get from here (y studs, moving v, pushed a) towards target
local function steerPush(mode, target, y, v, a)
    local lead = AI.lead
    local want = mode.kp * (target - (y + v * lead))
    want = want > mode.vmax and mode.vmax or want < -mode.vmax and -mode.vmax or want
    local push = mode.ka * (want - (v + a * lead))
    return push > mode.amax and mode.amax or push < -mode.amax and -mode.amax or push
end

-- accel is what the controller believes the car is doing, actual what it really does, pending the command already
-- sent that has not reached the wheels
local function search(active, scores, car, body, sideways, accel, actual, pending, previous, mode)
    local dt, steps, edge, comfort = AI.dt, AI.steps, AI.edge, AI.comfort
    local belief = 1 - math.exp(-dt / AI.lag)
    local take, strength = AI.follow, AI.strength
    -- past the edge already: every move would count as an instant hit and the first one tried would win, so
    -- there being outside only costs, the more the further, and the quickest way back is chosen
    local outside = math.abs(body) > edge

    -- the pathfinder expects what the car really reaches, the controller keeps asking for more
    local predict = { kp = mode.kp, ka = mode.ka, vmax = mode.seen, amax = mode.amax }

    -- plays steps first..last towards target; y, v, the two accelerations and the command on its way
    local function play(y, v, m, a, p, first, last, target)
        local cost, thin = 0, nil
        for k = first, last do
            local push = steerPush(predict, target, y, v, m)
            m = m + (push - m) * belief
            a = a + (p * strength - a) * take
            p = push
            v = v + a * dt
            y = y + v * dt
            if outside then
                if math.abs(y) > edge then
                    cost = cost + 150 * (math.abs(y) - edge)
                end
            elseif (y > edge and v > 0) or (y < -edge and v < 0) then
                return y, v, m, a, p, cost, (k - 1) * dt, 2, thin
            end
            local row = active[k]
            for i = 1, #row do
                local o = row[i]
                local gap = math.abs(y - o.offset) - o.need
                if o.touching then
                    cost = cost + math.max(0.5 - gap, 0) * AI.touchCost
                elseif gap < 0 then
                    return y, v, m, a, p, cost, (k - 1) * dt, -gap, thin
                end
                if not o.touching and gap < AI.tight then
                    cost = cost + AI.thinCost
                    thin = thin or (k - 1) * dt
                end
                if not o.touching and gap < comfort then
                    cost = cost + (comfort - gap) ^ 2 * (AI.urgency - k / steps)
                end
            end
            local marks = scores[k]
            for i = 1, #marks do
                local side = marks[i] - (y - car.centre)
                if side >= -AI.leftReach and side <= AI.rightReach then
                    cost = cost - AI.reward
                end
            end
        end
        return y, v, m, a, p, cost, nil, 0, thin
    end

    local crowds = {}
    local function crowded(x)
        if AI.crowd <= 0 and not AI.lanes then
            return 0
        end
        if not crowds[x] then
            local sum = 0
            for _, o in ipairs(AI.cars) do
                if o.ds > 0 and o.ds < AI.crowdReach and math.abs(o.offset - x) < 6 then
                    sum = sum + 1 - o.ds / AI.crowdReach
                end
            end
            local later = 0
            if AI.lanes then -- between two lanes: part of each
                local at = math.clamp(x / 12.5, -1, 1)
                local side = at < 0 and AI.lanes[1] or AI.lanes[3]
                later = AI.lanes[2] + (side - AI.lanes[2]) * math.abs(at)
            end
            crowds[x] = sum * AI.crowd + later
        end
        return crowds[x]
    end
    local best, kept    -- which way it was already going, if it is really on the move
    local going = previous and math.abs(sideways) > 5 and (previous.aim - body) * sideways > 0 and previous.aim - body
    local function offer(cost, hit, depth, thin, x1, x2, switch)
        if hit then
            -- a graze is better than a full hit, and a later one better than an early one
            cost = 1000000 + 100000 * math.min(depth, 2) - 30000 * hit + math.min(cost, 1000)
                + (previous and AI.hold * math.abs(x1 - previous.aim) or 0)
        end
        local onward = going and (x1 - body) * going > 0
        if not best or cost < best.cost or (onward and (not kept or cost < kept.cost)) then
            local move = { cost = cost, hit = hit, thin = thin, aim = x1, later = x2, switch = switch * dt, mode = mode }
            if not best or cost < best.cost then
                best = move
            end
            if onward and (not kept or cost < kept.cost) then
                kept = move
            end
        end
    end
    local firsts, late = {}, {}
    for x = -AI.reach, AI.reach, AI.firstStep do
        firsts[#firsts + 1] = x
    end
    if previous then
        firsts[#firsts + 1] = previous.aim
    end
    for _, x1 in ipairs(firsts) do
        for _, switch in ipairs(AI.switches) do
            local y, v, m, a, p, cost, hit, depth, thin = play(body, sideways, accel, actual, pending, 1, switch, x1)
            if hit then
                offer(cost, hit, depth, thin, x1, x1, switch) -- no steadiness cost: getting clear comes first
            else
                for x2 = -AI.reach, AI.reach, AI.secondStep do
                    local _, _, _, _, _, more, later, deep, narrow = play(y, v, m, a, p, switch + 1, steps, x2)
                    -- Stick with where it was heading (x2), not with what it was doing this instant (x1): holding
                    -- on to x1 and leaving the move to "later" meant the move kept being put off until too late
                    local steady = previous and (AI.steady * math.abs(x1 - previous.aim) + AI.steadyLater * math.abs(x2 - previous.later)) or 0
                    local effort = AI.effortNow * math.abs(x1 - body) + AI.effortTurn * math.abs(x2 - x1) + AI.effortEnd * math.abs(x2)
                    offer(cost + more + (later and 0 or steady + effort + crowded(x2)), later, deep, thin or narrow, x1, x2, switch)
                    if AI.third > 0 and later and later > 0.6 then
                        late[#late + 1] = { later = later, x1 = x1, x2 = x2, switch = switch, cost = cost + steady + effort, thin = thin,
                            y = y, v = v, m = m, a = a, p = p }
                    end
                end
            end
        end
    end
    if AI.third > 0 and best and best.hit then
        -- no way through in two parts: carry the moves that get furthest on with a third one
        table.sort(late, function(one, two)
            return one.later > two.later
        end)
        for n = 1, math.min(AI.third, #late) do
            local l = late[n]
            for branch = l.switch + 3, math.floor(l.later / dt) - 2, 3 do
                local y, v, m, a, p, cost, hit, _, thin = play(l.y, l.v, l.m, l.a, l.p, l.switch + 1, branch, l.x2)
                if not hit then
                    for x3 = -AI.reach, AI.reach, AI.secondStep do
                        local _, _, _, _, _, more, last, _, narrow = play(y, v, m, a, p, branch + 1, steps, x3)
                        if not last then
                            offer(l.cost + cost + more + 20, nil, 0, l.thin or thin or narrow, l.x1, l.x2, l.switch)
                        end
                    end
                end
            end
        end
    end
    if AI.commit and kept and not kept.hit and (not kept.thin or best.thin) and (best.aim - body) * going < 0 then
        return kept
    end
    return best
end

-- returns the move to make: aim, the sideways limits to drive it with, and hit, the seconds until contact
-- (nil when the move is clear)
local function planMove(obstacles, car, body, sideways, accel, speed, passed, previous, actual, pending)
    actual, pending = actual or accel, pending or accel
    AI.cars = obstacles
    local far = AI.farCost > 0 and AI.steps + AI.farSteps
    local ride = (far or AI.pull > 0) and rideOf(speed, 0, far or AI.steps) or nil
    local active, scores = buildSteps(obstacles, car, speed, passed, body, ride)
    AI.lanes = far and lanesAhead(obstacles, car, ride, AI.steps, far) or false
    AI.searches = 1
    local move = search(active, scores, car, body, sideways, accel, actual, pending, previous, AI.calm)
    local function swerveHard()
        if move.hit then
            AI.searches = AI.searches + 1
            local swerve = search(active, scores, car, body, sideways, accel, actual, pending, previous, AI.hard)
            if swerve.cost < move.cost then
                move = swerve
            end
        end
    end
    -- a little slower now can open a gap that is shut at full speed: the smallest slowing that does is taken
    local function slowEarly()
        if move.hit and AI.easeMax > 0 and move.hit < AI.easeWithin then
            for n = 1, AI.easeTries do
                local drop = AI.easeMax * n / AI.easeTries
                local slower = rideOf(speed, drop, far or AI.steps)
                local active2, scores2 = buildSteps(obstacles, car, speed, passed, body, slower)
                AI.lanes = far and lanesAhead(obstacles, car, slower, AI.steps, far) or false
                AI.searches = AI.searches + 1
                local eased = search(active2, scores2, car, body, sideways, accel, actual, pending, previous, AI.calm)
                if not eased.hit then
                    eased.easeTo = speed - drop
                    move = eased
                    return
                end
            end
        end
    end
    if AI.easeFirst > 0 then
        slowEarly()
        swerveHard()
    else
        swerveHard()
        slowEarly()
    end
    return move
end

---------------- lanes: find a way through the traffic ----------------
-- The road ahead is laid out as three lanes against time. A route is a chain of "stay" and "change to the next
-- lane"; the one that gets furthest with the fewest changes is taken, so the brake is only used when no route
-- gets through. Offsets are across the real road (0 = middle lane centre, right positive).
local LANE = {
    x = { -12, 0, 12 }, -- where the car drives in each lane (traffic sits near -13, 0, 13; the barrier is close beyond)
    traffic = { -13, 0, 13 },
    steps = 30, -- tenths of a second looked ahead
    change = 9, -- tenths of a second one lane change takes
    decide = 14, -- tenths of a second: with the own lane clear this long, a change can wait
    leave = 5, -- the old lane must stay free this long into a change
    enter = 4, -- the new one must be free from here on
    pad = 4.5, -- studs of length added at each end
    margin = 0.8, -- side room wanted beyond the two crash boxes
    move = 16, -- the longest a change is checked for contact, in tenths of a second
    arrived = 3, -- studs from the lane centre that count as there
    settle = 2, -- tenths of a second still checked after arriving
    decel = 200, -- studs/s2 counted on for braking; with the brake boost 319 to 468 were measured, so there is slack
    gap = 45, -- studs left over when braking for a closed road
    ease = 1000, -- how far to slow (studs/s) for a contact half a second away
}

-- seconds until steering towards x would touch a car, checked only while the car is on its way there
local function contact(cars, car, x, y, v, a, speed, mode)
    local dt = AI.dt
    local belief = 1 - math.exp(-dt / AI.lag)
    local predict = { kp = mode.kp, ka = mode.ka, vmax = mode.seen, amax = mode.amax }
    local m, p, start, settled = a, a, y, 0
    for k = 1, LANE.move do
        local push = steerPush(predict, x, y, v, m)
        m = m + (push - m) * belief
        a = a + (p * AI.strength - a) * AI.follow
        p = push
        v = v + a * dt
        y = y + v * dt
        for _, o in ipairs(cars) do
            local closing = speed - o.speed
            local now, was = o.ds - closing * k * dt, o.ds - closing * (k - 1) * dt
            if math.min(now, was) < car.front + o.halfLength + LANE.pad
                and math.max(now, was) > car.rear - o.halfLength - LANE.pad then
                local need = car.half + math.max(o.halfWidth, 1.45)
                local side = math.abs(y - o.lane)
                local beside = o.ds < car.front + o.halfLength and o.ds > car.rear - o.halfLength
                if beside then
                    -- already next to it: only a real touch counts, and moving away from it never does
                    if side < need and side < math.abs(start - o.lane) then
                        return k * dt
                    end
                elseif side < need + LANE.margin then
                    return k * dt
                end
            end
        end
        if math.abs(y - x) < LANE.arrived then -- there: what comes later in that lane is the route's business
            settled = settled + 1
            if settled > LANE.settle then
                break
            end
        end
    end
    return nil
end

-- which lane is taken during which tenth of a second ahead
local function occupied(cars, car, speed)
    local dt, steps = AI.dt, LANE.steps
    local taken = { {}, {}, {} }
    for _, o in ipairs(cars) do
        local closing = speed - o.speed
        local low = car.rear - o.halfLength - LANE.pad
        local high = car.front + o.halfLength + LANE.pad
        local from, to
        if math.abs(closing) < 1 then
            if o.ds > low and o.ds < high then
                from, to = 0, steps * dt
            end
        else
            local a, b = (o.ds - high) / closing, (o.ds - low) / closing
            from, to = math.min(a, b), math.max(a, b)
        end
        if from and to > 0 and from < steps * dt then
            for j = 1, 3 do
                if math.abs(o.lane - LANE.traffic[j]) < 7 then
                    for k = math.max(math.floor(from / dt) + 1, 1), math.min(math.floor(to / dt) + 1, steps) do
                        taken[j][k] = true
                    end
                end
            end
        end
    end
    return taken
end

-- clear road ahead in a lane, in studs to the next car's tail
local function room(cars, car, centre)
    local best = 10000
    for _, o in ipairs(cars) do
        if math.abs(o.lane - centre) < 7 and o.ds > car.rear - o.halfLength then
            best = math.min(best, o.ds - car.front - o.halfLength)
        end
    end
    return best
end

-- the route from lane "start" that gets furthest: returns the lane to head for now and how far in time it gets
local function route(taken, start, rooms, banned)
    local steps, change = LANE.steps, LANE.change
    local reach = {}
    for k = 0, steps do
        reach[k] = {}
    end
    reach[0][start] = { changes = 0, first = start }
    -- move now only once the own lane is about to close: moving as soon as another looks as good swaps back and forth
    local soon = false
    for k = 1, LANE.decide do
        soon = soon or taken[start][k] == true
    end
    local function prefer(first, other)
        if (first == start) ~= (other == start) then
            return (first == start) ~= soon
        end
        return rooms[first] > rooms[other] + 60
    end
    local function offer(k, j, changes, first)
        local old = reach[k][j]
        if not old or changes < old.changes or (changes == old.changes and prefer(first, old.first)) then
            reach[k][j] = { changes = changes, first = first }
        end
    end
    local function free(j, a, b)
        for k = a, math.min(b, steps) do
            if taken[j][k] then
                return false
            end
        end
        return true
    end
    for k = 0, steps - 1 do
        for j = 1, 3 do
            local s = reach[k][j]
            if s then
                if not taken[j][k + 1] then
                    offer(k + 1, j, s.changes, s.first)
                end
                for n = j - 1, j + 1, 2 do
                    if n >= 1 and n <= 3 and not (k == 0 and banned[n])
                        and free(j, k + 1, k + LANE.leave) and free(n, k + LANE.enter, k + change) then
                        offer(math.min(k + change, steps), n, s.changes + 1, k == 0 and n or s.first)
                    end
                end
            end
        end
    end
    for k = steps, 1, -1 do
        local best
        for j = 1, 3 do
            local s = reach[k][j]
            if s and (not best or s.changes < best.changes or (s.changes == best.changes
                and (rooms[j] > rooms[best.lane] + 120
                    or (rooms[j] > rooms[best.lane] - 120 and prefer(s.first, best.first))))) then
                best = { changes = s.changes, first = s.first, lane = j }
            end
        end
        if best then
            return best.first, k
        end
    end
    return start, 0
end

-- at, v, a: where the car is across the road, its sideways speed and push. Returns the lane to hold, its offset,
-- how hard to steer for it, whether to brake now, and the fastest speed that is still safe (nil when open)
local function lanePlan(cars, car, at, v, a, speed, lane)
    if not lane then
        lane = at < -6 and 1 or at > 6 and 3 or 2
    end
    local taken = occupied(cars, car, speed)
    local rooms = { room(cars, car, LANE.traffic[1]), room(cars, car, LANE.traffic[2]), room(cars, car, LANE.traffic[3]) }
    local banned, pick, reached, mode = {}, lane, 0, AI.calm
    local closing = math.max(speed - 91, 1)
    -- half way through a change, finish it unless that would actually hit: changing back costs the time needed
    local committed = math.abs(at - LANE.x[lane]) > 3 and not contact(cars, car, LANE.x[lane], at, v, a, speed, AI.calm)
    if committed then
        local _, far = route(taken, lane, rooms, banned)
        reached = far
    end
    for _ = 1, committed and 0 or 3 do
        pick, reached = route(taken, lane, rooms, banned)
        mode = (rooms[lane] < closing * 1.0 and pick ~= lane) and AI.hard or AI.calm
        if pick == lane or not contact(cars, car, LANE.x[pick], at, v, a, speed, mode) then
            break
        end
        if not contact(cars, car, LANE.x[pick], at, v, a, speed, AI.hard) then
            mode = AI.hard
            break
        end
        banned[pick], pick, mode = true, lane, AI.calm
    end
    -- the route ends within a second: any lane that can still be reached with a quick wheel beats driving on
    if reached < 12 then
        local best, score = nil, -1
        for j = 1, 3 do
            local touch = contact(cars, car, LANE.x[j], at, v, a, speed, AI.hard)
            local s = (touch or 10) * 10000 + math.min(rooms[j], 2000) + (j == lane and 1 or 0)
            if s > score then
                best, score = j, s
            end
        end
        pick, mode = best, AI.hard
    end
    local cap = nil
    if reached < LANE.steps then -- the road closes: be slow enough to stop behind it
        local wall = math.min(reached * AI.dt * closing, rooms[pick] + 20)
        cap = wall > LANE.gap and 91 + math.sqrt(2 * LANE.decel * (wall - LANE.gap)) or 70
    end
    local touch = contact(cars, car, LANE.x[pick], at, v, a, speed, mode)
    if touch and touch < 0.5 then
        local slower = math.max(91, speed - LANE.ease)
        cap = math.min(cap or slower, slower)
    end
    return pick, LANE.x[pick], mode, cap ~= nil and speed > cap + 8, cap
end
local function log(text)
    appendfile(CFG.log, text .. "\n")
    print(text)
end

local function stopRequested()
    return _G.DriveRun ~= runId
end

local function pause(seconds)
    local untilTime = tick() + seconds
    while tick() < untilTime and not stopRequested() do
        task.wait(0.05)
    end
end

local function wheelParts(car)
    local folder = car.model:FindFirstChild("Wheels")
    local parts = {}
    for _, name in ipairs({ "FL", "FR", "RL", "RR" }) do
        local wheel = folder and folder:FindFirstChild(name)
        if wheel then
            parts[#parts + 1] = wheel
        end
    end
    return parts
end

-- Matcha has no AssemblyAngularVelocity property, so spin is cleared through the primitive
local function stopPart(part)
    part.AssemblyLinearVelocity = Vector3.new(0, 0, 0)
    local primitive = readValue("uintptr", part.Address + PART_PRIMITIVE)
    if primitive and primitive > 0x10000 then
        writeVector(primitive + PRIM_ANGULAR, 0, 0, 0)
    end
end

local function stopCar(car)
    stopPart(car.weight)
    for _, wheel in ipairs(wheelParts(car)) do
        stopPart(wheel)
    end
end

local function readCash()
    local stats = lp:FindFirstChild("leaderstats")
    local cash = stats and stats:FindFirstChild("Cash")
    local xp = lp:FindFirstChild("XP")
    return cash and cash.Value or 0, xp and xp.Value or 0
end

local function comboLabel()
    local label = lp:FindFirstChild("PlayerGui")
    for _, name in ipairs({ "InGameHUD", "ComboUI", "Streak", "Message" }) do
        label = label and label:FindFirstChild(name)
    end
    return label
end

-- idle guard: a small mouse nudge and an F13 tap, only while Roblox is the focused window
local activity = { last = 0, held = false, nudge = 2 }
local function keepActive(now)
    if activity.held and now - activity.last > 0.1 then
        keyrelease(0x7C)
        activity.held = false
    elseif CFG.activitySeconds > 0 and now - activity.last >= CFG.activitySeconds and isrbxactive() then
        activity.last, activity.held, activity.nudge = now, true, -activity.nudge
        mousemoverel(activity.nudge, 0)
        keypress(0x7C)
    end
end

---------------- mouse drive: real car physics, throttle held, steering by cursor ----------------
-- The chassis mouse mode (R): left button = throttle, right button = brake, cursor left/right = steering.
local MD = {
    centreX = 960, cursorY = 300, -- for a 1920x1080 view, fitted to the real one by MD.fitScreen; kept high, away from buttons
    deadPixels = 66, fullPixels = 568, -- measured with 29_mouse_calib.lua (MSteerWidth 67)
    lookSeconds = 0.42, minLook = 60,
    firstGain = 0.56, -- rad/s of turning per unit of steering (fit_delay.ps1); adapted slowly while driving
    damp = 0.25, -- how strongly the measured turn rate corrects the steering
    maxSteer = 0.45, bendSteer = 0.95, brakeSteer = 0.45, -- most lock while braking above 200 studs/s
    maxSpeed = 445, -- studs/s, 218 mph. The boosted engine reaches about 490
    -- braking is the last resort: for traffic only when no steering move avoids a contact this soon
    gainSlope = 0, -- the faster the car, the less it turns for the same steering: share lost per stud/s above 350
    planEvery = 0.07, brakeAbove = 130, brakeHold = 0.1, bendPreview = 0.12, thinWithin = 1.2,
    liftWithin = 0, -- new habit: let go of the throttle this long before a contact no move avoids (0 = off)
    lastResort = 1.2, -- seconds
    slide = 0, slideRate = 5.5, slideGain = 6, -- steer by the slide angle (0 = off, 1 = fully); how fast the car follows its nose, and how fast to turn it
    bendResort = 0, -- added to it in a medium bend
    easeHold = 0.03,
    grip = 240, -- sideways studs/s2 allowed in a bend
    -- bends are also limited by the turn rate they need. A correction that built up over time (trim) made the
    -- steering swing from side to side and has been taken out
    turnRate = 0.4, -- rad/s a bend may need
    brakePlan = 150, -- studs/s2 the car can count on when slowing ahead of a bend
    -- the only speed change on top of the best run: bends on the map (43_curve.lua), curvature in radians per stud.
    -- Straight road never touches these
    bendAt = 0.0005, bendSpeed = 410, sharpBend = 0.0008, sharpSpeed = 370, mapExcess = 15,
    bendExcess = 40, -- this far over a bend's speed before the brake is used rather than just lifting off
    slowFloor = 200, -- a bend never asks for less than this
    thinSpeed = 420, -- (206 mph) throttle held back to this while a gap barely wider than the car is coming up
    recoverSpeed = 90, -- after a crash or a slide: this slow (about traffic speed) until straight on the road again
}
-- game.ReplicatedStorage.Shared.SpeedUnits.MphPerStud and StreakHud.SpeedStep/MaxSpeedFactor, read 2026-12-30:
-- the streak's speed factor is mph / 30.8, up to 10; from 210 mph the combo timer drains at half rate
local MPH_PER_STUD = 0.49
CFG.log = "drive_log.txt"
local seconds = _G.DriveSeconds or math.huge
_G.DriveSeconds = nil
-- the car keeps its own engine and brakes unless a run asks for the boost (user, 2026-12-30: the new car is fast
-- enough). The brake still has to move to the W key, or braking would freeze the steering
local useBoost = _G.DriveBoost -- true: engine, brakes and steering; "engine": engine and brakes; "brakes": the brakes only
if useBoost ~= "brakes" and useBoost ~= "engine" then
    useBoost = useBoost == true
end
_G.DriveBoost = nil
MD.maxSpeed = _G.DriveMaxSpeed or MD.maxSpeed -- a lower top speed for the first run with a car not measured yet
_G.DriveMaxSpeed = nil
MD.thinSpeed = math.max(MD.thinSpeed, MD.maxSpeed - 60) -- a tight gap only lifts off a little below the top speed
-- lane driving: hold a lane, change only when the whole change is clear (see lanePlan)
local laneMode = _G.DriveLanes == true
_G.DriveLanes = nil
local waitForRoad = _G.DriveWaitForRoad -- seconds to wait for the car to be parked on the highway
_G.DriveWaitForRoad = nil

-- The highway is one loop. Two diagonal walls cross all three lanes on the straight where its end runs back
-- past its start: "Grass" walls at z -1525 (measured with 40_end_probe.lua) and "Roads" walls at z 1196
-- (45_straight_probe.lua), both on 2026-12-30. A map update can move them or add more.
local JOINT = { name = "Wall", xMin = -3520, xMax = -3476, yMin = 58, yMax = 70,
    spans = { { -1550, -1500 }, { 1170, 1225 } },
    straight = { x = -3498, width = 100, zMin = -3500, zMax = 3600 }, every = 1.2 }

-- the car being driven is the one the dashboard belongs to: a borrowed car carries its owner's name, not ours
local carByName = findCar

-- a car that is taken away can leave its dashboard behind, so there may be two: take the one whose car is in
-- the world and nearest to you
local function dashboard()
    local root = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
    local best, nearest
    for _, gui in ipairs(lp.PlayerGui:GetChildren()) do
        if gui.Name == "A-Chassis Interface" and gui:FindFirstChild("Values") then
            local link = gui:FindFirstChild("Car")
            local model = link and link.Value
            local seat = model and Workspace:FindFirstChild(model.Name) and model:FindFirstChild("DriveSeat")
            if seat then
                local away = root and (seat.Position - root.Position).Magnitude or 0
                if not nearest or away < nearest then
                    best, nearest = gui, away
                end
            end
        end
    end
    return best
end
findCar = function()
    local panel = dashboard()
    local link = panel and panel:FindFirstChild("Car")
    local model = link and link.Value
    local seat = model and model:FindFirstChild("DriveSeat")
    local body = model and model:FindFirstChild("Body")
    local weight = body and body:FindFirstChild("#Weight")
    if seat and weight then
        return { model = model, body = body, seat = seat, weight = weight }
    end
    return carByName()
end

-- a parked car with its dashboard left up is not a car being driven: you have to be in the seat
local function seated(seat)
    local root = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
    return root ~= nil and (root.Position - seat.Position).Magnitude < 6
end

local function atJoint(z, margin)
    for _, span in ipairs(JOINT.spans) do
        if z > span[1] - margin and z < span[2] + margin then
            return true
        end
    end
    return false
end

-- Stronger engine and brakes and a quicker steering wheel, on this client only and put back on exit. The chassis
-- re-reads its tune table every frame (RefreshTuneCache), so writing the table takes effect at once.
local BOOST = { BrakeForce = 40000, BrakeAccel = 1, Horsepower = 1400, SteerSpeed = 0.25, ReturnSpeed = 0.25 }
-- In mouse mode the right button freezes the cursor, which is the steering. The brake is moved to the W key
-- by copying the table value of another binding that already holds W (MouseClutch).
local BRAKE_KEY = 0x57
-- this car's own values (decompiled "A-Chassis Tune"), used when a cut-off run left the boost in place
local STOCK = { BrakeForce = 5000, BrakeAccel = 0.2, Horsepower = 650, SteerSpeed = 0.09, ReturnSpeed = 0.1 }

-- where the chassis keeps them is remembered for this car, and only used again while every one of those places still
-- holds exactly the value it held; otherwise they are searched for again
local function findBoost(car)
    local known, address = PREPARED.boost, car and car.model.Address
    if known and known.car == address then
        local same = true
        for _, e in ipairs(known.tune) do
            same = same and readValue("double", e.addr) == e.value
        end
        for _, e in ipairs(known.keys) do
            same = same and readValue("uintptr", e.addr) == e.value
        end
        if same then
            PREPARED.how = "remembered"
            return known
        end
    end
    PREPARED.boost, PREPARED.how = nil, "searched"
    local want = {}
    for key in pairs(BOOST) do
        want[key] = "number"
    end
    -- the lookup now and then comes back empty, so several keys of the same table are tried. A car has one such
    -- table (two right after a respawn); anything much larger is not the chassis and must not be written to
    local found = {}
    for _, anchor in ipairs({ "SteerSpeed", "BrakeForce", "FinalDrive", "LockToLock", "BrakeAccel" }) do
        found = findgc(anchor, want) or {}
        if #found > 0 and #found <= 30 then
            break
        end
        found = {}
        task.wait(0.3)
    end
    local fresh = { car = address, tune = {}, keys = {} }
    for _, e in ipairs(found) do
        fresh.tune[#fresh.tune + 1] = { key = e.key, addr = e.addr, value = readValue("double", e.addr) }
    end
    for _, e in ipairs(findgc("MouseShiftDown", { MouseBrake = "userdata", MouseClutch = "userdata" })) do
        fresh.keys[#fresh.keys + 1] = { key = e.key, addr = e.addr, value = readValue("uintptr", e.addr) }
    end
    if #fresh.tune > 0 and #fresh.keys > 0 then
        PREPARED.boost = fresh
    end
    return fresh
end

local function boostCar(car)
    local saved, found = {}, findBoost(car)
    for _, e in ipairs(found.tune) do
        local brake = string.sub(e.key, 1, 5) == "Brake"
        local asked = useBoost == true or (useBoost == "brakes" and brake)
            or (useBoost == "engine" and (brake or e.key == "Horsepower"))
        local old = asked and BOOST[e.key] and memory_read("double", e.addr)
        if old and old > 0 and old <= BOOST[e.key] then -- a car that is stronger already keeps its own value
            saved[#saved + 1] = { addr = e.addr, old = old == BOOST[e.key] and STOCK[e.key] or old, kind = "double", key = e.key, new = BOOST[e.key] }
            memory_write("double", e.addr, BOOST[e.key])
        end
    end
    local values, key, brakes = #saved, nil, {}
    for _, e in ipairs(found.keys) do
        if e.key == "MouseClutch" then
            key = memory_read("uintptr", e.addr)
        else
            brakes[#brakes + 1] = e.addr
        end
    end
    local bound = false
    if key and #brakes <= 30 then
        for _, addr in ipairs(brakes) do
            local old = memory_read("uintptr", addr)
            memory_write("uintptr", addr, key)
            bound = memory_read("uintptr", addr) == key or bound
            saved[#saved + 1] = { addr = addr, old = old, kind = "uintptr" }
        end
    end
    return saved, values, bound
end

-- switches off collision for the wall pieces, on this client only. They stream in as the car gets near, so this
-- is repeated while the car is on that straight. Only the two folders that hold them are looked into
-- (Workspace.Map.Map.Roads and Roads.Grass, found 2026-12-30): a scan of the whole map while parts stream in and
-- out is the suspected cause of Matcha freezing.
-- No wall part is remembered between calls: every freeze that could be traced came while parts found earlier had
-- since streamed out, so they are looked up afresh each time.
local function openJoint(collide)
    local map = Workspace:FindFirstChild("Map")
    map = map and map:FindFirstChild("Map")
    local roads = map and map:FindFirstChild("Roads")
    local grass = roads and roads:FindFirstChild("Grass")
    local found, solid, stuck = 0, 0, 0 -- pieces in sight, pieces that were solid, pieces that stayed solid
    for _, holder in ipairs({ roads, grass }) do
        for _, part in ipairs(holder:GetChildren()) do
            if part.Name == JOINT.name then
                local ok, p = pcall(function() return part.Position end)
                if ok and p and p.X > JOINT.xMin and p.X < JOINT.xMax and atJoint(p.Z, 0) and p.Y > JOINT.yMin and p.Y < JOINT.yMax then
                    found = found + 1
                    pcall(function()
                        solid = solid + (part.CanCollide and 1 or 0)
                        part.CanCollide = collide == true
                        stuck = stuck + (part.CanCollide and 1 or 0)
                    end)
                end
            end
        end
    end
    return found, solid, stuck
end

-- what was seen on the last stretch before a wall: logged once the car is past it, or has hit it
function MD.wallReport(how)
    local w = MD.wall
    if w then
        log(string.format("wall %s: %d checks, %d pieces, %d turned solid again and were opened, %d would not open",
            how, w.checks, w.pieces, w.again, w.stuck))
        MD.wall = nil
    end
end

-- the last step reached, so that a freeze can be traced to the call that caused it
local function crumb(name)
    writefile("drive_step.txt", string.format("%s %.2f", name, tick()))
end
-- one lap of a lane: its last stretch runs on past its first point, so it is cut there and joined up
local function closeLap(points)
    local first, a, b = points[1], points[#points - 1], points[#points]
    local dx, dz = b.x - a.x, b.z - a.z
    local t = ((first.x - a.x) * dx + (first.z - a.z) * dz) / math.max(dx * dx + dz * dz, 0.001)
    if t < 0 or t > 1 or math.sqrt((a.x + dx * t - first.x) ^ 2 + (a.z + dz * t - first.z) ^ 2) > 10 then
        return nil
    end
    local lap = {}
    for i = 1, #points - 1 do
        lap[#lap + 1] = points[i]
    end
    lap[#lap + 1] = { x = first.x, y = first.y, z = first.z }
    return lap
end

-- the lanes are straight pieces with sharp kinks, which no car at full speed can follow: drive a rounded copy,
-- and remember (dev) how far right of it the real road lies, because traffic stays on the real road
local SPACING = 20
local function roundPath(raw)
    local samples, i = {}, 1
    for s = 0, raw.length, SPACING do
        while i < raw.segments and raw.s[i + 1] < s do
            i = i + 1
        end
        local a, b = raw.points[i], raw.points[i + 1]
        local t = math.clamp((s - raw.s[i]) / math.max(raw.s[i + 1] - raw.s[i], 0.001), 0, 1)
        samples[#samples + 1] = { x = a.x + (b.x - a.x) * t, y = a.y + (b.y - a.y) * t, z = a.z + (b.z - a.z) * t }
    end
    local function average(list, radius)
        local sx, sz, out = { [0] = 0 }, { [0] = 0 }, {}
        for k, p in ipairs(list) do
            sx[k], sz[k] = sx[k - 1] + p.x, sz[k - 1] + p.z
        end
        for k, p in ipairs(list) do
            local r = math.min(radius, k - 1, #list - k)
            out[k] = { x = (sx[k + r] - sx[k - r - 1]) / (2 * r + 1), y = p.y, z = (sz[k + r] - sz[k - r - 1]) / (2 * r + 1) }
        end
        return out
    end
    local path = buildPath(average(average(samples, 4), 4))
    path.dev = {}
    for k = 1, path.segments do
        local a, b, real = path.points[k], path.points[k + 1], samples[k]
        local dx, dz = b.x - a.x, b.z - a.z
        local length = math.max(math.sqrt(dx * dx + dz * dz), 0.001)
        path.dev[k] = ((real.x - a.x) * -dz + (real.z - a.z) * dx) / length
    end
    return path
end

-- settings found by simulator training
MD.damp = 0.51201
AI.lead = 0.25419
AI.tight = 0.71458
MD.lastResort = 1.02371
AI.margin = 0.7337
AI.comfort = 5.99293
AI.hold = 492.87872
AI.lag = 0.09874
AI.follow = 0.65934
AI.edge = 12.81932
AI.reach = 12.1663
AI.firstStep = 1.47206
AI.secondStep = 3.35239
AI.steps = 21
AI.switches[1] = 3
AI.switches[2] = 6
AI.switches[3] = 9
AI.switches[4] = 15
AI.calm.kp = 2.62403
AI.calm.ka = 5.18914
AI.calm.vmax = 25.48449
AI.calm.seen = 14.8797
AI.hard.kp = 3.27335
AI.hard.vmax = 33.34413
AI.hard.seen = 21.73244
AI.hard.amax = 149.98959
MD.thinSpeed = 408.25087
MD.maxSpeed = 452.59209
MD.recoverSpeed = 106.76355
MD.maxSteer = 0.40371
AI.thinCost = 104.0581
AI.touchCost = 422.73336
AI.urgency = 1.56474
AI.steady = 2.13844
AI.steadyLater = 0.97331
AI.effortNow = 0.13142
AI.effortTurn = 0.50427
AI.effortEnd = 0.55319
AI.pad = 1.12144
AI.padReach = 197.07408
AI.padMax = 3.31025
AI.crowd = 19.64335
AI.crowdReach = 460.65652
MD.planEvery = 0.04768
MD.brakeAbove = 126.86453
MD.brakeHold = 0.0943
MD.bendPreview = 0.17701
MD.thinWithin = 1.33621
MD.liftWithin = 1.05294
MD.bendSpeed = 425.57153
MD.sharpSpeed = 288.38368
MD.bendAt = 0.00041
MD.sharpBend = 0.00069
MD.gainSlope = 0.00136
AI.bendMargin = 0.8764
AI.marginGrow = 0.2232
AI.third = 3
AI.pull = 0.04438
AI.farCost = 36.38682
AI.farSteps = 21
AI.farChange = 8
AI.easeMax = 78.10844
AI.easeWithin = 1.72997
MD.easeHold = 0.02475
MD.bendResort = 0.07211
AI.wideMargin = 0.6

-- the chassis steers by how far the cursor is from the middle of the view, as a share of the view's width
function MD.fitScreen()
    local ok, x, y = pcall(function()
        local size = Workspace.CurrentCamera.ViewportSize
        return size.X, size.Y
    end)
    if not ok or type(x) ~= "number" or type(y) ~= "number" or x < 400 or y < 300 then
        return "not readable, 1920x1080 assumed"
    end
    MD.centreX, MD.cursorY = math.floor(x / 2), math.floor(300 * y / 1080)
    MD.deadPixels, MD.fullPixels = MD.deadPixels * x / 1920, MD.fullPixels * x / 1920
    return string.format("%.0fx%.0f", x, y)
end

-- tries the cursor on both sides; an equal amount of steering is expected. If it is not, the window does not start at
-- the screen's corner or this car's mouse steering is wider or narrower, and the centre and width are corrected.
-- Returns whether the cursor steers at all
function MD.calibrate(values)
    local function steeringAt(x, side)
        local seen, before = 0, nil
        for nudge = 1, 8 do
            mousemoveabs(x + nudge % 2, MD.cursorY)
            task.wait(0.05)
            seen = values.MouseSteerOn.Value and values.SteerT.Value or 0
            if before and seen * side > 0.05 and math.abs(seen - before) < 0.02 then
                break
            end
            before = seen
        end
        return seen
    end
    local centre, dead, full = MD.centreX, MD.deadPixels, MD.fullPixels
    local right, left, steers, even = 0, 0, false, false
    for _ = 1, 5 do
        local reach = MD.deadPixels + 0.4 * MD.fullPixels
        right = steeringAt(math.floor(MD.centreX + reach), 1)
        left = steeringAt(math.floor(MD.centreX - reach), -1)
        steers = steers or math.abs(right) > 0.2 or math.abs(left) > 0.2
        local off, amount = (right + left) / 2, (right - left) / 2
        even = math.abs(off) < 0.04 and math.abs(amount - 0.4) < 0.06
        if even or not steers then
            break
        end
        MD.centreX = math.floor(MD.centreX - off * MD.fullPixels + 0.5)
        if right > 0.05 and right < 0.95 and left < -0.05 and left > -0.95 then
            local scale = math.clamp(reach / (amount * MD.fullPixels + MD.deadPixels), 0.5, 2)
            MD.deadPixels, MD.fullPixels = MD.deadPixels * scale, MD.fullPixels * scale
        end
    end
    if not even then -- no better than the view's size says
        MD.centreX, MD.deadPixels, MD.fullPixels = centre, dead, full
    end
    mousemoveabs(MD.centreX, MD.cursorY)
    MD.tested = string.format("centre %d, full steering at %.0f pixels, test right %.2f left %.2f%s", MD.centreX,
        MD.deadPixels + MD.fullPixels, right, left, even and "" or " UNEVEN")
    return steers
end

local function main()    writefile(CFG.log, "")
    MD.screen = MD.fitScreen()
    local car = findCar()
    local geometry = car and measureCar(car)
    local interface = dashboard()
    if not waitForRoad and (not geometry or not interface) then
        log("DRIVE DONE sit in your car first")
        return
    end
    local values = interface and interface.Values
    local lanes = PREPARED.lanes or readLanes()
    for _ = 1, 4 do
        if #lanes == 3 then
            break
        end
        task.wait(1)
        lanes = readLanes()
    end
    if #lanes ~= 3 then
        log("DRIVE DONE lanes not readable; a game update may have moved them")
        return
    end
    for _, lane in ipairs(lanes) do
        lane.path = lane.path or buildPath(lane.points)
    end
    PREPARED.lanes = lanes
    local marks = { lanes = tick() - askedAt }
    if waitForRoad then
        print("WAITING for the car to be parked on the highway")
        local untilTime, since = tick() + waitForRoad, nil
        while tick() < untilTime and _G.DriveRun == runId do
            local current = findCar()
            local ready = false
            if current and isrbxactive() and seated(current.seat) and current.weight.AssemblyLinearVelocity.Magnitude < 8 then
                local p = current.seat.Position
                for _, lane in ipairs(lanes) do
                    local hit = project(lane.path, p.X, p.Y, p.Z, 1, lane.path.segments)
                    ready = ready or (hit ~= nil and hit.distance < 15)
                end
            end
            since = ready and (since or tick()) or nil
            if since and tick() - since > 0.2 and dashboard() and measureCar(current) then
                car = current
                geometry = measureCar(car)
                interface = dashboard()
                values = interface.Values
                break
            end
            task.wait(0.1)
        end
        if not since or not geometry or not values then
            log("DRIVE DONE the car was never parked on the highway")
            return
        end
    end
    if _G.DriveRun ~= runId then
        return -- switched off while still waiting
    end
    marks.parked = tick() - askedAt
    local start = car.seat.Position
    local hits, middle, spread = {}, nil, nil
    for i, lane in ipairs(lanes) do
        hits[i] = project(lane.path, start.X, start.Y, start.Z, 1, lane.path.segments)
        if not hits[i] then
            log("DRIVE DONE drive onto the highway first")
            return
        end
    end
    for i, hit in ipairs(hits) do
        local total = 0
        for _, other in ipairs(hits) do
            total = total + math.abs(hit.offset - other.offset)
        end
        if not spread or total < spread then
            middle, spread = i, total
        end
    end
    for i = 1, 3 do
        if math.abs(hits[i].offset - hits[i % 3 + 1].offset) < 5 then
            PREPARED.lanes = nil
            log("DRIVE DONE two of the lanes read are the same one; arm it again")
            return
        end
    end
    local lap = closeLap(lanes[middle].path.points)
    if not lap then
        PREPARED.lanes = nil
        log("DRIVE DONE the lane no longer runs past its start; the map has changed")
        return
    end
    local path = roundPath(buildPath(lap))
    log("wall pieces in sight and opened: " .. openJoint())
    local own = project(path, start.X, start.Y, start.Z, 1, path.segments)
    if not own then
        log("DRIVE DONE drive onto the highway first")
        return
    end
    local look = car.seat.CFrame.LookVector
    if own.distance > 30 then -- facing the wrong way is fine: the loop turns the car around slowly
        log(string.format("DRIVE DONE park on the lanes facing along the traffic first (%.1f studs off, facing %.2f)",
            own.distance, look.X * own.dirX + look.Z * own.dirZ))
        return
    end
    local focusBy = tick() + 20
    while not isrbxactive() and tick() < focusBy do
        task.wait(0.2) -- time to click the Roblox window
    end
    if not isrbxactive() then
        log("DRIVE DONE click the Roblox window first")
        return
    end

    local function pointAt(s)
        s = s % path.length
        local low, high = 1, path.segments
        while low < high do
            local mid = math.floor((low + high + 1) / 2)
            if path.s[mid] <= s then
                low = mid
            else
                high = mid - 1
            end
        end
        local a, b = path.points[low], path.points[low + 1]
        local length = math.max(path.s[low + 1] - path.s[low], 0.001)
        local t = math.clamp((s - path.s[low]) / length, 0, 1)
        return a.x + (b.x - a.x) * t, a.z + (b.z - a.z) * t, (b.x - a.x) / length, (b.z - a.z) / length
    end

    -- how far the real road lies right of the rounded line at s, blended between samples: in a sharp kink it
    -- changes by several studs from one sample to the next
    local function devAt(s)
        s = s % path.length
        local low, high = 1, path.segments
        while low < high do
            local mid = math.floor((low + high + 1) / 2)
            if path.s[mid] <= s then
                low = mid
            else
                high = mid - 1
            end
        end
        local t = math.clamp((s - path.s[low]) / math.max(path.s[low + 1] - path.s[low], 0.001), 0, 1)
        local a, b = path.dev[low], path.dev[low % path.segments + 1]
        return a + (b - a) * t
    end

    -- road direction averaged over a stretch, so it turns gradually instead of jumping at joints
    local function heading(s)
        local ax, az = pointAt(s - 30)
        local bx, bz = pointAt(s + 30)
        local x, z = bx - ax, bz - az
        local length = math.max(math.sqrt(x * x + z * z), 0.001)
        return x / length, z / length
    end

    local function tap(code)
        keypress(code)
        task.wait(0.08)
        keyrelease(code)
        task.wait(0.3)
    end
    mousemoveabs(MD.centreX, MD.cursorY)
    for _ = 1, 3 do -- the key is now and then missed right after taking over
        if values.MouseSteerOn.Value then
            break
        end
        keypress(0x52) -- R: chassis mouse drive on
        task.wait(0.08)
        keyrelease(0x52)
        local untilTime = tick() + 0.9
        while not values.MouseSteerOn.Value and tick() < untilTime do
            task.wait(0.03)
        end
    end
    local ready = MD.calibrate(values)
    for _ = 1, 2 do
        if ready then
            break
        end
        tap(0x52)
        task.wait(0.5)
        ready = MD.calibrate(values)
    end
    if not ready then
        log("DRIVE DONE the cursor does not steer the car; is a menu covering the game?")
        return
    end

    marks.mouse = tick() - askedAt
    log("screen " .. MD.screen .. ", steering " .. MD.tested)
    local saved, boosted, brakeBound = boostCar(car)
    for _ = 1, 3 do -- reading the game memory now and then comes back empty
        if boosted > 0 or not useBoost then
            break
        end
        task.wait(1)
        saved, boosted, brakeBound = boostCar(car)
    end
    log(string.format("boost: %d chassis values changed, brake on W %s", boosted, tostring(brakeBound)))
    for _, item in ipairs(saved) do
        if item.key == "Horsepower" then
            log(string.format("horsepower %.0f -> %.0f", item.old, item.new))
        end
    end
    if useBoost and boosted == 0 then -- a boosted run was asked for; do not start one without it
        for _, item in ipairs(saved) do
            memory_write(item.kind, item.addr, item.old)
        end
        tap(0x52)
        log("DRIVE DONE the car's engine settings were not found; respawn the car and try again")
        return
    end
    local function brakeDown()
        if brakeBound then
            keypress(BRAKE_KEY)
        else
            mouse2press()
        end
    end
    local function brakeUp()
        if brakeBound then
            keyrelease(BRAKE_KEY)
        else
            mouse2release()
        end
    end
    local primitive = readValue("uintptr", car.weight.Address + PART_PRIMITIVE)
    local label = comboLabel()
    local lastMessage = label and label.Text or ""
    local cashStart, xpStart = readCash()
    local started, lastLog = tick(), tick()
    local plan
    local mapped = MD.maxSpeed -- the speed the bends marked on the map allow
    local allowed, speedSum, speedTime, fastTime, sight = MD.maxSpeed, 0, 0, 0, 0
    local braked = { ease = 0, traffic = 0, bend = 0, turned = 0 } -- how often the brake was needed, and why
    local lastSave = 0    local gain, steer = MD.firstGain, 0
    local passed, passedCount = {}, 0
    local lastRefresh, lastPlan, lastMouse, lastTrace, dither = 0, 0, 0, 0, 0
    local lastTime = started
    local reason, topSpeed = "time up", 0
    local crashes, bestCombo, brakes, tightest, planTime = 0, 0, 0, 99, 0
    local turnedSince, stuckSince, deafSince, lostSince
    local stucks = 0
    local lastTraffic = started
    local pressed, braking = false, false
    local trace, crashRows = {}, {}
    local turnSmooth, accel, lastPush = 0, 0, 0
    local recovering, settledSince = false, nil
    local laps, lastS, lastOpen, opened = 0, own.s, 0, 0
    local brakeHold, brakeFrom, brakeSince, decelSum, decelCount = 0, 0, 0, 0, 0

    -- nose against the barrier: back away with the wheel the other way. In this chassis, holding the right
    -- button from a standstill selects reverse and drives backwards; the throttle then brakes and shifts forward.
    local function gearValue()
        local gear = values:FindFirstChild("Gear")
        return gear and gear.Value
    end
    local function backOut(forwardSteer, duration)
        mouse1release()
        brakeUp()
        local x = MD.centreX + (forwardSteer > 0 and -1 or 1) * (MD.deadPixels + MD.fullPixels)
        for nudge = 1, 6 do
            mousemoveabs(x + nudge % 2, MD.cursorY)
            task.wait(0.04)
        end
        brakeDown()
        local untilTime, pressedAt = tick() + duration, tick()
        while tick() < untilTime and isrbxactive() and _G.DriveRun == runId do
            task.wait(0.05)
            -- reverse is now and then not taken: let go of the brake and press it again
            if gearValue() ~= -1 and tick() - pressedAt > 0.7 and car.weight.AssemblyLinearVelocity.Magnitude < 3 then
                brakeUp()
                task.wait(0.25)
                brakeDown()
                pressedAt = tick()
            end
        end
        log(string.format("backed out: gear %s, speed %.0f", tostring(gearValue()),
            car.weight.AssemblyLinearVelocity.Magnitude))
        brakeUp()
    end

    -- the car can be respawned or removed at any time; its instances and tune memory are then stale
    local function sameCar()
        local current = findCar()
        return current ~= nil and current.model.Address == car.model.Address
            and dashboard() ~= nil
    end

    local heldLane, followCap, outSince
    local gasSince, gasSpeed

    local function step()
        local now = tick()
        local dt = math.clamp(now - lastTime, 0, 0.1)
        lastTime = now
        if _G.DriveRun ~= runId then
            return "turned off"
        end
        if not isrbxactive() then
            return "Roblox window lost focus"
        end
        crumb("car")
        if not sameCar() then
            return "the car is gone (respawned or removed)"
        end
        local position = car.seat.Position
        local cf = car.weight.CFrame
        own = project(path, position.X, position.Y, position.Z, own.index - 3, 10)
        if not own or math.abs(own.offset) > CFG.maxOffset then
            MD.wallReport("not passed")
            return "left the lanes"
        end
        if own.s < lastS - path.length / 2 then
            laps = laps + 1
            log(string.format("LAP %d done at %.0f s: passed %d, crashes %d", laps, now - started, passedCount, crashes))
        end
        lastS = own.s
        -- at speed the driver and seat positions can be read a frame apart, so one far reading is not proof
        if seated(car.seat) then
            outSince = nil
        elseif not outSince then
            outSince = now
            log(string.format("seat read as empty at %.0f s, speed %.0f", now - started, car.weight.AssemblyLinearVelocity.Magnitude))
        elseif now - outSince > 0.5 then
            return "you are no longer in the car"
        end
        crumb("dashboard")
        local panel = dashboard()
        local fresh = panel and panel:FindFirstChild("Values")
        if fresh and fresh:FindFirstChild("Gear") and fresh:FindFirstChild("SteerT") and fresh:FindFirstChild("MouseSteerOn") then
            if fresh.Address ~= values.Address then
                log(string.format("the dashboard was replaced at %.0f s", now - started))
            end
            values, lostSince = fresh, nil
        else
            lostSince = lostSince or now
            pressed, braking = false, false
            mouse1release()
            brakeUp()
            if now - lostSince > 5 then
                return "the car's dashboard is gone"
            end
            return
        end
        crumb("straight")
        local zone = JOINT.straight
        -- the game can put pieces back after they were opened: close to a wall they are looked at all the time
        local near = math.abs(position.X - zone.x) < zone.width and atJoint(position.Z + cf.LookVector.Z * 225, 250)
        if not near then
            MD.wallReport("passed")
        end
        if now - lastOpen > (near and 0.1 or JOINT.every) and math.abs(position.X - zone.x) < zone.width
            and position.Z > zone.zMin and position.Z < zone.zMax then
            lastOpen = now
            crumb("walls")
            local count, solid, stuck = openJoint()
            if near then
                local w = MD.wall or { checks = 0, pieces = 0, again = 0, stuck = 0 }
                w.checks, w.pieces = w.checks + 1, math.max(w.pieces, count)
                w.again, w.stuck = w.again + (opened > 0 and solid or 0), math.max(w.stuck, stuck)
                MD.wall = w
            end
            if count > opened then
                opened = count
                log(string.format("wall pieces in sight and opened: %d (car at z %.0f)", count, position.Z))
            end
        elseif math.abs(position.X - zone.x) > zone.width * 3 then
            opened = 0
        end
        if cf.UpVector.Y < 0.8 then
            return "car is tipping"
        end

        crumb("message")
        local message = label and label.Text or ""
        if message ~= lastMessage then
            lastMessage = message
            if string.sub(message, 1, 7) == "CRASHED" then
                crashes = crashes + 1 -- the game slows the car; it just keeps driving
                recovering, settledSince = true, nil
                -- keep what led up to it
                local rows = { "---- crash " .. crashes }
                for i = math.max(#trace - 60, 1), #trace do
                    rows[#rows + 1] = trace[i]
                end
                crashRows[#crashRows + 1] = table.concat(rows, "\n")
                if #crashRows > 20 then
                    table.remove(crashRows, 1)
                end
                writefile("drive_crash.txt", table.concat(crashRows, "\n"))
            end
            bestCombo = math.max(bestCombo, tonumber(string.match(message, "(%d+)X$")) or 0)
        end
        crumb("keepActive")
        keepActive(now) -- payouts stop when the game sees no real input
        crumb("refresh")
        if now - lastRefresh > 0.4 then
            lastRefresh = now
            crumb("traffic")
            refreshObstacles()
            crumb("traffic done")
        end

        crumb("collect")
        local velocity = car.weight.AssemblyLinearVelocity
        local speed = math.sqrt(velocity.X ^ 2 + velocity.Z ^ 2)
        topSpeed = math.max(topSpeed, speed)
        local body = own.offset + geometry.centre
        local roadX, roadZ = heading(own.s)
        local ux, uz = pointAt(own.s - 10)
        local vx, vz = pointAt(own.s + 10)
        local ulen = math.max(math.sqrt((vx - ux) ^ 2 + (vz - uz) ^ 2), 0.001)
        local sideways = (-velocity.X * (vz - uz) + velocity.Z * (vx - ux)) / ulen -- right of the road is positive, same frame as the offsets
        local obstacles = collectObstacles(path, own, now)
        for i = #obstacles, 1, -1 do -- a borrowed car is under another name and would count as a car in the way
            if obstacles[i].address == car.seat.Address then
                table.remove(obstacles, i)
            end
        end
        if #obstacles > 0 then
            lastTraffic = now
        elseif passedCount > 0 and now - lastTraffic > 25 then
            return "no traffic left on this part of the highway; start again from the beginning"
        end
        for _, o in ipairs(obstacles) do
            -- where it will be beside the rounded line by the time the car gets there
            local t = math.clamp(o.ds / math.max(speed - o.speed, 30), 0, 3)
            local there = own.s + o.ds
            o.lane = o.offset - devAt(there) -- across the real road, for lane driving
            o.offset = o.lane + devAt(there + o.speed * t)
        end
        for _, o in ipairs(obstacles) do
            if o.ds > 80 then
                passed[o.address] = nil -- traffic models are reused: far ahead again means a new car to pass
            end
            if o.ds < 0 and o.ds > -60 and not passed[o.address] then
                passed[o.address] = true
                passedCount = passedCount + 1
            end
            if o.ds > geometry.rear - o.halfLength and o.ds < geometry.front + o.halfLength then
                tightest = math.min(tightest, math.abs(o.offset - body) - geometry.half - o.halfWidth)
            end
        end

        -- the turn rate wobbles with the suspension, so it is smoothed. The sideways push is not measured at all:
        -- it is what the last commands will have produced by now, the same lag the pathfinder plays through
        turnSmooth = turnSmooth + ((readValue("float", primitive + PRIM_ANGULAR + 4) or 0) - turnSmooth) * math.min(dt / 0.07, 1)
        local turnRate = turnSmooth -- left positive
        accel = accel + (lastPush - accel) * (1 - math.exp(-dt / AI.lag)) -- rightward, studs/s2
        crumb("plan")
        -- how hard the road itself turns here, and so what part of the car's turning moves it across the road
        local px, pz = heading(own.s + speed * MD.bendPreview - 40)
        local qx, qz = heading(own.s + speed * MD.bendPreview + 40)
        local bend = math.atan2(pz * qx - px * qz, px * qx + pz * qz) / 80 -- left positive
        if not plan or now - lastPlan > MD.planEvery then
            lastPlan = now
            local t0 = tick()
            -- not the measured turn rate: it is jittery, and fed with it the pathfinder changed its mind all the time
            if laneMode then
                local x, mode, stop
                heldLane, x, mode, stop, followCap = lanePlan(obstacles, geometry, body - devAt(own.s), sideways, accel,
                    math.max(speed, 120), heldLane)
                local at = x + devAt(own.s + speed * 0.2) -- back to the rounded line the steering works in
                plan = { aim = at, later = at, switch = 0, mode = mode, hit = stop and 0.5 or nil }
            else
                AI.cap = math.min(allowed or MD.maxSpeed, mapped or MD.maxSpeed)
                if AI.bendMargin > 0 or MD.bendResort ~= 0 then
                    local worst = 0
                    for d = 0, 400, 80 do
                        local ax, az = heading(own.s + d - 40)
                        local bx, bz = heading(own.s + d + 40)
                        worst = math.max(worst, math.abs(math.atan2(az * bx - ax * bz, ax * bx + az * bz)) / 80)
                    end
                    AI.bendNow = math.min(worst / 0.0005, 2)
                end
                plan = planMove(obstacles, geometry, body, sideways, accel, math.max(speed, 120), passed, plan)
            end
            planTime = math.max(planTime, tick() - t0)

            -- the speed the bends ahead allow; traffic is the pathfinder's job
            allowed, mapped = MD.maxSpeed, MD.maxSpeed
            for d = 0, 560, 70 do
                local ax, az = heading(own.s + d - 40)
                local bx, bz = heading(own.s + d + 40)
                local curve = math.abs(math.atan2(az * bx - ax * bz, ax * bx + az * bz)) / 80
                if curve > 0.00001 then
                    local atBend = math.min(math.sqrt(MD.grip / curve), MD.turnRate / curve)
                    allowed = math.min(allowed, math.sqrt(atBend ^ 2 + 2 * MD.brakePlan * d))
                end
                local cap = (curve >= MD.sharpBend and MD.sharpSpeed) or (curve >= MD.bendAt and MD.bendSpeed)
                if cap then
                    mapped = math.min(mapped, math.sqrt(cap ^ 2 + 2 * MD.brakePlan * d))
                end
            end
            allowed = math.max(allowed, MD.slowFloor)
        end
        for _, o in ipairs(obstacles) do
            sight = math.max(sight, o.ds)
        end
        speedSum, speedTime = speedSum + speed * dt, speedTime + dt
        if speed * MPH_PER_STUD >= 200 then
            fastTime = fastTime + dt
        end
        local aim, mode = plan.aim, plan.mode
        crumb("steer")
        -- steer by sideways motion: how fast to drift towards the goal, then how hard to turn for that
        local lookNow = cf.LookVector
        local facing = lookNow.X * roadX + lookNow.Z * roadZ
        if facing > 0.7 then
            turnedSince = nil
        else
            turnedSince = turnedSince or now
            if now - turnedSince > 30 then
                return "car is turned away from the road"
            end
        end
        -- the same sideways behaviour the pathfinder played through
        local push = steerPush(mode, aim, body, sideways, accel) -- rightward, studs/s2
        lastPush = push
        local turning = push / math.max(speed, 60) -- rightward
        if MD.slide > 0 and speed > 120 then
            local slip = (velocity.X * lookNow.Z - velocity.Z * lookNow.X) / speed -- nose right of the way it travels
            local need = math.clamp((turning - bend * speed) / MD.slideRate, -0.3, 0.3)
            turning = turning + MD.slide * MD.slideGain * (need - slip)
        end
        local wanted = bend * speed - turning -- turn rate, left positive

        local speedGain = 1 - MD.gainSlope * (math.clamp(speed, 150, 461) - 350)
        if math.abs(steer) > 0.1 and speed > 80 then
            local seen = -turnRate / (steer * speedGain)
            if seen > 0.2 and seen < 2 then
                gain = math.clamp(gain + (seen - gain) * 0.001, 0.35, 0.9)
            end
        end
        -- sharp bends need more lock than straight road, where a low cap keeps the car calm
        local steerLimit = speed < 130 and 0.6
            or math.clamp((math.abs(bend) * speed + math.abs(push) / speed) / (gain * speedGain) + 0.2, MD.maxSteer, MD.bendSteer)
        steer = math.clamp(-(wanted + MD.damp * (wanted - turnRate)) / (gain * speedGain), -steerLimit, steerLimit)
        if facing <= 0.7 and speed < 150 then -- spun by a crash: turn back to the road with full lock
            local off = math.atan2(lookNow.Z * roadX - lookNow.X * roadZ, facing) -- left positive
            steer = math.clamp(-1.5 * off, -1, 1)
        end

        crumb("brake")
        -- flooring the throttle on full lock after a knock spins the car into the barrier, so get straight first
        if facing < 0.9 or math.abs(turnRate) > 1.5 then
            recovering, settledSince = true, nil
        end
        if recovering then
            if facing > 0.97 and math.abs(turnRate) < 0.4 and math.abs(body) < 14 then -- the outer lanes are 13 out
                settledSince = settledSince or now
                if now - settledSince > 0.3 then
                    recovering = false
                end
            else
                settledSince = nil
            end
        end
        local limit = recovering and MD.recoverSpeed or allowed
        limit = math.min(limit, mapped)
        if followCap then -- something in the lane ahead: no faster than it
            limit = math.min(limit, followCap)
        end
        -- brake only when steering cannot solve it
        local turned = facing <= 0.7 and speed < 150
        local why
        if plan.hit and plan.hit < MD.lastResort + MD.bendResort * AI.bendNow and speed > MD.brakeAbove then
            why = "traffic"
        elseif plan.easeTo and speed > plan.easeTo and speed > MD.brakeAbove then
            why = "ease"
        elseif speed > limit + MD.bendExcess then
            why = recovering and "turned" or "bend"
        elseif speed > mapped + MD.mapExcess then
            why = "bend"
        elseif turned and speed > 50 then
            why = "turned"
        end
        if why then
            brakeHold = now + (why == "ease" and MD.easeHold or MD.brakeHold)
        end
        local mustBrake = now < brakeHold
        if mustBrake and not braking then
            braking, brakes = true, brakes + 1
            braked[why or "turned"] = braked[why or "turned"] + 1
            brakeFrom, brakeSince = speed, now
            if pressed then
                pressed = false
                mouse1release()
            end
            brakeDown()
        elseif braking and not mustBrake then
            braking = false
            brakeUp()
            if now - brakeSince > 0.25 then
                decelSum, decelCount = decelSum + (brakeFrom - speed) / (now - brakeSince), decelCount + 1
            end
        end
        -- braking at speed with a lot of lock on makes the car rotate much harder than it is asked to
        if mustBrake and speed > 200 and speed <= mapped then
            steer = math.clamp(steer, -MD.brakeSteer, MD.brakeSteer)
        end
        crumb("mouse")
        if now - lastMouse >= 0.012 then
            -- the chassis reads the cursor only when it moves, so it is nudged by a pixel every time
            lastMouse, dither = now, 1 - dither
            local pixels = math.abs(steer) < 0.004 and 0 or (MD.deadPixels + MD.fullPixels * math.abs(steer))
            mousemoveabs(MD.centreX + math.floor(steer < 0 and -pixels or pixels) + dither, MD.cursorY)
        end
        local steerValue = values:FindFirstChild("SteerT")
        if math.abs(steer) > 0.25 and steerValue and math.abs(steerValue.Value) < 0.02 then
            deafSince = deafSince or now
            if now - deafSince > 0.6 then
                deafSince, pressed, braking = nil, false, false
                mouse1release()
                brakeUp()
                log("mouse drive dropped out; switching it on again")
                tap(0x52)
                lastTime = tick()
                return
            end
        else
            deafSince = nil
        end
        -- stopped with the throttle down means the nose is against something, whichever way it faces
        if speed > 80 then
            stucks = 0
        end
        if speed < 6 and now - started > 5 then
            stuckSince = stuckSince or now
            if now - stuckSince > 1.5 then
                stuckSince, pressed, braking, brakeHold = nil, false, false, 0
                stucks = stucks + 1
                backOut(steer, math.min(1 + 1.2 * stucks, 5)) -- further back each time it did not get clear
                lastTime = tick()
                return
            end
        else
            stuckSince = nil
        end
        crumb("throttle")
        local thin = plan.thin and plan.thin < MD.thinWithin
        local throttle = not braking and not (plan.hit and plan.hit < MD.liftWithin) and speed < (turned and 35 or thin and math.min(limit, MD.thinSpeed) or limit) -- turning around is done at walking pace
        if pressed and throttle and speed < 200 then -- held for a second without gaining speed: the press got lost
            if not gasSince then
                gasSince, gasSpeed = now, speed
            elseif now - gasSince > 1 then
                if speed < gasSpeed + 3 then
                    pressed = false
                    mouse1release()
                    log(string.format("throttle pressed again at %.0f s, speed %.0f", now - started, speed))
                end
                gasSince = nil
            end
        else
            gasSince = nil
        end
        if throttle and not pressed and not gasSince then
            pressed = true
            mouse1press()
        elseif pressed and not throttle then
            pressed = false
            mouse1release()
        end

        if now - lastTrace >= 0.04 then
            lastTrace = now
            local near = {}
            for _, o in ipairs(obstacles) do
                if o.ds > -30 and o.ds < 400 then
                    near[#near + 1] = string.format("(%.1f,%.0f,w%.1f)", o.offset, o.ds, o.halfWidth * 2)
                end
            end
            trace[#trace + 1] = string.format("t=%.2f v=%.0f cap=%.0f body=%.2f lat=%.1f turn=%.3f aim=%.1f then=%.1f@%.1f %s hit=%s brake=%s steer=%.3f gain=%.2f c=%d thin=%s gas=%s gear=%s %s",
                now - started, speed, allowed, body, sideways, turnRate, aim, plan.later, plan.switch,
                mode == AI.hard and "HARD" or "calm", plan.hit and string.format("%.1f", plan.hit) or "-",
                braking and "Y" or "-", steer, gain, crashes, plan.thin and string.format("%.1f", plan.thin) or "-", pressed and "Y" or "-", tostring(gearValue()) .. string.format(" s=%.0f", own.s), table.concat(near, " "))
            if #trace > 2400 then
                table.remove(trace, 1)
            end
        end
        crumb("log")
        MD.turns = (MD.turns or 0) + 1
        if now - lastLog > 10 then
            local rate = MD.turns / (now - lastLog)
            lastLog, MD.turns = now, 0
            local cash, xp = readCash()
            log(string.format("t=%.0f speed=%.0f (%.0f mph) passed=%d crashes=%d best combo=%dX cash +%d plan %.0f ms, steering %.0f times a second, brakes: traffic %d bend %d early %d",
                now - started, speed, speed * MPH_PER_STUD, passedCount, crashes, bestCombo, cash - cashStart, planTime * 1000, rate,
                braked.traffic, braked.bend, braked.ease))
        end
        crumb("save")
        if now - lastSave > 15 then -- so that a hang does not lose the record
            lastSave = now
            writefile("drive_trace.txt", table.concat(trace, "\n"))
        end
    end

    -- Q is also the chassis' shift-down key: switching on with it can leave the car in neutral or reverse
    for _ = 1, 3 do
        if (tonumber(gearValue()) or 1) >= 1 then
            break
        end
        tap(0x45) -- E: shift up
    end
    _G.DriveStats = { started = started, cash = cashStart } -- for the cash per hour on screen
    log(string.format("DRIVE start: position %d, car half width %.2f, %.1f s after switching on (lanes %.1f, parked %.1f, mouse %.1f, engine %s)", math.floor(own.s), geometry.half, tick() - askedAt, marks.lanes, marks.parked, marks.mouse, PREPARED.how or "-"))
    while tick() - started < seconds and _G.DriveRun == runId do
        local ok, result = pcall(step)
        if not ok then
            reason = "script error: " .. tostring(result)
            break
        end
        if result then
            reason = result
            break
        end
        crumb("wait")
        task.wait()
    end
    if _G.DriveRun ~= runId and reason == "time up" then
        reason = "turned off"
    end
    _G.DriveStats = nil
    local driven = tick() - started
    local here = sameCar()
    log("stopping: " .. reason)

    -- let go of the throttle and brake to a stop with the wheel straight
    mouse1release()
    mousemoveabs(MD.centreX, MD.cursorY)
    brakeUp()
    if here and isrbxactive() and reason ~= "turned off" then
        brakeDown()
        local brakeUntil = tick() + 6
        while tick() < brakeUntil and isrbxactive() and car.weight.AssemblyLinearVelocity.Magnitude > 8 do
            task.wait(0.05)
        end
    end
    brakeUp()
    mouse2release()
    for _, item in ipairs(here and saved or {}) do -- the car goes back to its own settings
        memory_write(item.kind, item.addr, item.old)
    end
    log(string.format("braking measured %.0f studs/s2 over %d brakings", decelSum / math.max(decelCount, 1), decelCount))
    local steerOn = here and values:FindFirstChild("MouseSteerOn")
    if steerOn and isrbxactive() and steerOn.Value then
        tap(0x52) -- back to normal driving
    end
    if here and not atJoint(car.seat.Position.Z, 60) then
        openJoint(true)
    end
    writefile("drive_trace.txt", table.concat(trace, "\n"))
    log(string.format("average %.0f mph, 200+ mph for %.0f%% of the time, farthest traffic seen %.0f studs",
        speedSum / math.max(speedTime, 0.001) * MPH_PER_STUD, 100 * fastTime / math.max(speedTime, 0.001), sight))
    local cash, xp = readCash()
    log(string.format("DRIVE DONE %s after %.0f s: passed %d, crashes %d, best combo %dX, top speed %.0f, closest gap %.1f, brakes %d, cash +%d, xp +%d, about %d cash an hour",
        reason, driven, passedCount, crashes, bestCombo, topSpeed, tightest, brakes, cash - cashStart, xp - xpStart,
        math.floor((cash - cashStart) / math.max(driven, 1) * 3600)))
end

if onlyPrepare then
    task.spawn(function()
        pcall(function()
            if not PREPARED.lanes then
                local lanes = readLanes()
                if #lanes == 3 then
                    for _, lane in ipairs(lanes) do
                        lane.path = buildPath(lane.points)
                    end
                    PREPARED.lanes = lanes
                end
            end
            local car = findCar()
            if car then
                findBoost(car)
                PREPARED.car = car.model.Address
            end
        end)
        finished()
    end)
    return
end

task.spawn(function()
    local ok, problem = pcall(main)
    if not ok then
        print("driver error: " .. tostring(problem))
    end
    _G.DriveStats = nil
    finished()
end)
end

---------------- on/off switch ----------------
-- Q turns the driver on and off; the label in the top left corner shows which it is
local SWITCH_KEY = 0x51 -- Q
local LABEL = { x = 16, y = 90, size = 22 } -- screen pixels, below the game's top buttons

_G.DriveToggle = (_G.DriveToggle or 0) + 1 -- loading the script again replaces the previous copy
local copy = _G.DriveToggle
_G.DriveRun = (_G.DriveRun or 0) + 1 -- and stops whatever that copy was driving
if _G.DriveLabel then
    pcall(function()
        _G.DriveLabel:Remove()
    end)
end
local label = Drawing.new("Text")
label.Size, label.Outline = LABEL.size, true
label.Position = Vector2.new(LABEL.x, LABEL.y)
label.Visible = true
_G.DriveLabel = label

-- cash per hour of the run in progress; after switching off it keeps the last run's figure
if _G.DriveCashLabel then
    pcall(function()
        _G.DriveCashLabel:Remove()
    end)
end
_G.DriveStats = nil
local cashLabel = Drawing.new("Text")
cashLabel.Size, cashLabel.Outline = LABEL.size, true
cashLabel.Position = Vector2.new(LABEL.x, LABEL.y + LABEL.size + 4)
cashLabel.Color = Color3.fromRGB(255, 255, 255)
cashLabel.Text = "Cash per hour: --"
cashLabel.Visible = true
_G.DriveCashLabel = cashLabel

local function withCommas(number)
    local text, found = string.format("%d", number), 1
    while found > 0 do
        text, found = string.gsub(text, "^(-?%d+)(%d%d%d)", "%1,%2")
    end
    return text
end

local function showCash()
    local stats = _G.DriveStats
    if not stats then
        return
    end
    local driven = tick() - stats.started
    if driven < 10 then -- the first seconds would give a wild figure
        cashLabel.Text = "Cash per hour: calculating..."
        return
    end
    local board = game:GetService("Players").LocalPlayer:FindFirstChild("leaderstats")
    local cash = board and board:FindFirstChild("Cash")
    if cash then
        cashLabel.Text = "Cash per hour: " .. withCommas(math.floor((cash.Value - stats.cash) / driven * 3600))
    end
end

local function show(on)
    label.Text = on and "AI Driver Enabled" or "AI Driver Disabled"
    label.Color = on and Color3.fromRGB(0, 220, 80) or Color3.fromRGB(235, 50, 50)
end

local function ownCar()
    local prefix = game:GetService("Players").LocalPlayer.Name .. "_"
    for _, model in ipairs(game:GetService("Workspace"):GetChildren()) do
        if model.ClassName == "Model" and string.sub(model.Name, 1, #prefix) == prefix and model:FindFirstChild("DriveSeat") then
            return model.Address
        end
    end
end

task.spawn(function()
    local wanted, busy, stopping, held = false, false, false, false
    local nextLook, seenCar, seenAt, tries = 0, nil, 0, 0
    -- a run that ends on its own (window lost focus, car gone and so on) starts again once the car is parked on the
    -- highway, until Q is pressed. Five in a row that never got going switch it off
    local failures, retryAt, drove = 0, 0, 0
    show(false)
    while _G.DriveToggle == copy do
        local down = isrbxactive() and iskeypressed(SWITCH_KEY)
        if down and not held then
            wanted = not wanted
            failures, retryAt = 0, 0
            if wanted then
                cashLabel.Text = "Cash per hour: --"
            end
            show(wanted)
        end
        held = down
        if _G.DriveStats then
            drove = tick() - _G.DriveStats.started
        end
        if wanted and not busy and tick() >= retryAt then
            busy, stopping, drove = true, false, 0
            startDrive(function()
                busy = false
                if not stopping then -- it ended by itself
                    failures = drove > 30 and 0 or failures + 1
                    retryAt = tick() + 3
                    if failures >= 5 then
                        wanted = false
                        show(false)
                    end
                end
                stopping = false
            end)
        elseif not wanted and busy and not stopping then
            stopping = true
            _G.DriveRun = (_G.DriveRun or 0) + 1
        end
        -- switched off: get ready for the car that is out, so that Q starts it at once
        if not wanted and not busy and tick() >= nextLook then
            nextLook = tick() + 1
            local _, address = pcall(ownCar)
            address = type(address) == "number" and address or nil
            if address ~= seenCar then
                seenCar, seenAt, tries = address, tick(), 0
            elseif address and tick() - seenAt > 2 and tries < 3 and (PREPARED.car ~= address or not PREPARED.lanes) then
                tries = tries + 1
                busy, stopping = true, true
                label.Text = "AI Driver Getting ready..."
                label.Color = Color3.fromRGB(240, 190, 40)
                task.wait(0.1) -- lets the label show before the search
                startDrive(function()
                    busy, stopping = false, false
                    show(wanted)
                end, true)
            end
        end
        showCash()
        task.wait(0.05)
    end
end)

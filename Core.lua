-- BossMapPins (WoW 3.3.5a / Project Ascension)
-- Minimal dungeon map boss pins: real boss portrait, red X on kill, hover/click boss name,
-- plus automatic zero-config discovery & recording for Ascension custom dungeons.

local _, NS = ...
if not NS then
    BossMapPins_NS = BossMapPins_NS or {}
    NS = BossMapPins_NS
end

local BossData = NS.BossData or {}

-- Known Ascension custom dungeon boss NPC IDs (so even non-skull elite custom bosses are auto-recorded)
local KnownCustomBossIDs = {
    -- The Karazhan Crypts (卡拉赞地窖)
    [254401] = true, [254413] = true, [254406] = true, [254405] = true,
    [254495] = true, [254493] = true, [254414] = true, [254564] = true,
    -- Vaults of the Inquisition (审判地窖)
    [162703] = true, [162700] = true, [162704] = true,
    -- Road to De Other Side (前往彼界之路)
    [162716] = true, [162715] = true, [162711] = true,
    -- Tor'Watha (托尔瓦萨)
    [81045] = true, [81047] = true, [81049] = true, [81048] = true, [81186] = true, [81046] = true,
}

-- Case-insensitive lookup table + global NPC ID index for language-independent kill detection
local BossDataLower = {}
local BossByNPCID = {}
for k, v in pairs(BossData) do
    BossDataLower[string.lower(k)] = { key = k, list = v }
    for idx = 1, #v do
        local c = v[idx].c
        if type(c) == "number" then
            BossByNPCID[c] = BossByNPCID[c] or {}
            BossByNPCID[c][#BossByNPCID[c] + 1] = { mapKey = k, index = idx }
        elseif type(c) == "table" then
            for j = 1, #c do
                local cid = c[j]
                if type(cid) == "number" then
                    BossByNPCID[cid] = BossByNPCID[cid] or {}
                    BossByNPCID[cid][#BossByNPCID[cid] + 1] = { mapKey = k, index = idx }
                end
            end
        end
    end
end

-- Extract creature NPC ID from WoW 3.3.5a (TrinityCore / Ascension) GUID
-- 3.3.5a format: "0xF130002349001A2B" -> typeHex at pos 5 (3=unit, 5=vehicle), 24-bit entry at pos 7..12 (16-bit at 9..12)
local function GetNPCIDsFromGUID(guid)
    if not guid or type(guid) ~= "string" then
        return nil, nil
    end
    if string.sub(guid, 1, 2) == "0x" and #guid >= 12 then
        local typeHex = tonumber(string.sub(guid, 5, 5), 16)
        if typeHex == 3 or typeHex == 5 then
            local id24 = tonumber(string.sub(guid, 7, 12), 16)
            local id16 = tonumber(string.sub(guid, 9, 12), 16)
            return id24, (id16 ~= id24) and id16 or nil
        end
    end
    local idStr = string.match(guid, "^Creature%-%d+%-%d+%-%d+%-%d+%-(%d+)%-")
        or string.match(guid, "^Vehicle%-%d+%-%d+%-%d+%-%d+%-(%d+)%-")
    if idStr then
        return tonumber(idStr), nil
    end
    return nil, nil
end

local pins = {}
local activeInstanceKey = nil
local seenCustomBosses = {} -- [npcID] = unitName (session cache for auto-discovery on kill)
local pendingRunReset = false -- set when LFG enters a new dungeon or player leaves a group run outside instance
local wasInGroupInInstance = false -- distinguishes leaving a party/LFG run vs soloing and stepping out to repair

-- Dedicated tooltip frame parented to WorldMapFrame (works in BOTH fullscreen mode when UIParent is hidden AND windowed mode)
local tip = nil
local function GetTooltip()
    if not tip then
        tip = CreateFrame("GameTooltip", "BossMapPinsTooltip", WorldMapFrame or UIParent, "GameTooltipTemplate")
        tip:SetFrameStrata("TOOLTIP")
        tip:SetClampedToScreen(true)
    end
    return tip
end

-- SavedVariables initialization
local function EnsureDB()
    if type(BossMapPinsDB) ~= "table" then
        BossMapPinsDB = {}
    end
    if type(BossMapPinsDB.kills) ~= "table" then
        BossMapPinsDB.kills = {}
    end
    if type(BossMapPinsDB.subKills) ~= "table" then
        BossMapPinsDB.subKills = {}
    end
    if type(BossMapPinsGlobalDB) ~= "table" then
        BossMapPinsGlobalDB = {}
    end
    if type(BossMapPinsGlobalDB.custom) ~= "table" then
        BossMapPinsGlobalDB.custom = {}
    end
end

local function GetBossId(mapKey, bossKey)
    return mapKey .. ":" .. tostring(bossKey)
end

local function IsBossKilled(mapKey, bossKey)
    EnsureDB()
    return BossMapPinsDB.kills[GetBossId(mapKey, bossKey)] == true
end

local function SetBossKilled(mapKey, bossKey, killed)
    EnsureDB()
    local id = GetBossId(mapKey, bossKey)
    if killed then
        BossMapPinsDB.kills[id] = true
    else
        BossMapPinsDB.kills[id] = nil
        BossMapPinsDB.subKills[id] = nil
    end
end

-- Normalize dungeon floor matching Blizzard's 3.3.5a DungeonUsesTerrainMap logic
local function GetNormalizedFloor()
    local rawFloor = GetCurrentMapDungeonLevel() or 0
    local floorNum = rawFloor
    if DungeonUsesTerrainMap and DungeonUsesTerrainMap() then
        floorNum = floorNum - 1
        if floorNum < 0 then
            floorNum = 0
        end
    end
    return floorNum, rawFloor
end

-- Resolve current map key on WorldMapFrame (supports static Data.lua + auto-recorded custom maps)
local function GetCurrentWorldMapKey()
    local mapFile = GetMapInfo()
    if not mapFile or mapFile == "" then
        return nil, nil
    end

    if mapFile == "TheArgentColiseum" then
        local _, instType = GetInstanceInfo()
        if instType == "raid" then
            mapFile = "TheArgentColiseum_Raid"
        else
            mapFile = "TheArgentColiseum_Party"
        end
    end

    if BossData[mapFile] then
        return mapFile, BossData[mapFile]
    end
    local lower = BossDataLower[string.lower(mapFile)]
    if lower then
        return lower.key, lower.list
    end
    return mapFile, nil
end

-- Forward declaration so GetAllBossEntriesForMap can skip custom entries already promoted into Data.lua
local ExistsInStaticData

-- Combine static Data.lua bosses and account-wide auto-recorded custom bosses for a mapKey
local function GetAllBossEntriesForMap(mapKey, staticList)
    EnsureDB()
    local combined = {}
    if staticList then
        for i = 1, #staticList do
            combined[#combined + 1] = {
                bossKey = i,
                data = staticList[i],
                isCustom = false,
            }
        end
    end
    local customList = BossMapPinsGlobalDB.custom[mapKey]
    if customList then
        for i = 1, #customList do
            local cb = customList[i]
            if not (ExistsInStaticData and ExistsInStaticData(mapKey, cb.c, cb.zh)) then
                local cKey = "c" .. tostring(cb.c or i)
                combined[#combined + 1] = {
                    bossKey = cKey,
                    customIndex = i,
                    data = cb,
                    isCustom = true,
                }
            end
        end
    end
    return combined
end

-- Filter entries to current floor
local function GetMatchingBosses(entries)
    local floorNum, rawFloor = GetNormalizedFloor()
    local matched = {}
    for i = 1, #entries do
        if entries[i].data.f == floorNum then
            matched[#matched + 1] = entries[i]
        end
    end

    -- Fallback for single-floor instances where GetCurrentMapDungeonLevel() returns 0
    if #matched == 0 and rawFloor == 0 then
        local maxFloor = 0
        for i = 1, #entries do
            if (entries[i].data.f or 0) > maxFloor then
                maxFloor = entries[i].data.f or 0
            end
        end
        if maxFloor <= 1 then
            for i = 1, #entries do
                matched[#matched + 1] = entries[i]
            end
        end
    end

    return matched
end

-- Check if a boss (by npcID or name) already exists in static Data.lua for mapKey
ExistsInStaticData = function(mapKey, cid, name)
    if cid and BossByNPCID[cid] then
        for i = 1, #BossByNPCID[cid] do
            if BossByNPCID[cid][i].mapKey == mapKey then
                return true
            end
        end
    end
    local list = BossData[mapKey]
    if list and name and name ~= "" then
        for i = 1, #list do
            local b = list[i]
            if b.zh == name or b.en == name then
                return true
            end
            if b.u then
                for j = 1, #b.u do
                    if b.u[j] == name then
                        return true
                    end
                end
            end
        end
    end
    return false
end

-- Automatically record an Ascension custom dungeon boss into account-wide SavedVariables
local function AutoRecordCustomBoss(cid, bossName, isDeathEvent)
    if not cid or cid <= 0 or not bossName or bossName == "" then
        return nil, nil
    end

    local inInst, instType = IsInInstance()
    if not inInst or (instType ~= "party" and instType ~= "raid") then
        return nil, nil
    end

    -- Avoid interfering if user is actively looking at another zone on WorldMapFrame
    if not (WorldMapFrame and WorldMapFrame:IsShown()) then
        SetMapToCurrentZone()
    end

    local mapKey = GetCurrentWorldMapKey()
    if not mapKey or mapKey == "" then
        return nil, nil
    end

    -- Never duplicate a boss already built into Data.lua
    if ExistsInStaticData(mapKey, cid, bossName) then
        return nil, nil
    end

    local px, py = GetPlayerMapPosition("player")
    if not px or not py or (px <= 0 and py <= 0) then
        return nil, nil
    end

    local floorNum = GetNormalizedFloor()
    EnsureDB()
    local list = BossMapPinsGlobalDB.custom[mapKey]
    if not list then
        list = {}
        BossMapPinsGlobalDB.custom[mapKey] = list
    end

    -- Check if already auto-recorded in this map
    for i = 1, #list do
        local cb = list[i]
        if cb.c == cid or cb.zh == bossName then
            -- Refine position on first death if previously recorded from afar during pull
            if isDeathEvent and not cb.confirmed then
                cb.f = floorNum
                cb.x = math.floor(px * 10000 + 0.5) / 10000
                cb.y = math.floor(py * 10000 + 0.5) / 10000
                cb.confirmed = true
            end
            return mapKey, "c" .. tostring(cb.c or i)
        end
    end

    -- Save new custom boss entry (account-wide)
    local entry = {
        f = floorNum,
        x = math.floor(px * 10000 + 0.5) / 10000,
        y = math.floor(py * 10000 + 0.5) / 10000,
        zh = bossName,
        en = "",
        c = cid,
        confirmed = isDeathEvent and true or false,
    }
    list[#list + 1] = entry
    DEFAULT_CHAT_FRAME:AddMessage(string.format("|cffffd100[BossMapPins]|r 已自动收录副本首领：|cff00ff00%s|r（后续将自动在地图显示）", bossName))
    return mapKey, "c" .. tostring(cid)
end

-- Inspect a unit (target / mouseover / boss1..4) to auto-detect custom bosses & clear stale Red X if boss is alive
local function ScanUnitForCustomBoss(unit)
    if not unit or not UnitExists(unit) or UnitIsPlayer(unit) then
        return
    end
    if not UnitCanAttack("player", unit) then
        return
    end
    local inInst, instType = IsInInstance()
    if not inInst or (instType ~= "party" and instType ~= "raid") then
        return
    end

    local guid = UnitGUID(unit)
    local id1, id2 = GetNPCIDsFromGUID(guid)
    local cid = id1 or id2
    if not cid or cid <= 0 then
        return
    end

    -- Alive-boss sanity check: if a boss marked with Red X is visibly alive in front of us, clear its stale Red X
    if not UnitIsDead(unit) then
        local mapKey = activeInstanceKey
        local cleared = false
        for pass = 1, 2 do
            local checkId = (pass == 1) and id1 or id2
            if checkId and BossByNPCID[checkId] then
                for i = 1, #BossByNPCID[checkId] do
                    local e = BossByNPCID[checkId][i]
                    if (not mapKey or e.mapKey == mapKey) and IsBossKilled(e.mapKey, e.index) then
                        SetBossKilled(e.mapKey, e.index, false)
                        cleared = true
                    end
                end
            end
        end
        if mapKey and BossMapPinsGlobalDB and BossMapPinsGlobalDB.custom and BossMapPinsGlobalDB.custom[mapKey] then
            local clist = BossMapPinsGlobalDB.custom[mapKey]
            for i = 1, #clist do
                local cb = clist[i]
                if (id1 and cb.c == id1) or (id2 and cb.c == id2) then
                    local bKey = "c" .. tostring(cb.c or i)
                    if IsBossKilled(mapKey, bKey) then
                        SetBossKilled(mapKey, bKey, false)
                        cleared = true
                    end
                end
            end
        end
        if cleared and WorldMapFrame and WorldMapFrame:IsShown() then
            UpdatePins()
        end
    end

    local cls = UnitClassification(unit)
    local lvl = UnitLevel(unit)
    local isBoss = (cls == "worldboss") or (lvl == -1) or KnownCustomBossIDs[cid] or (id2 and KnownCustomBossIDs[id2])
    if not isBoss then
        return
    end

    local name = UnitName(unit)
    if not name or name == "" then
        return
    end

    seenCustomBosses[cid] = name
    if id2 then seenCustomBosses[id2] = name end
end

-- Optional AtlasLoot integration helper (safe when AtlasLoot is not installed)
local function GetAtlasLootAddon()
    if not _G.LibStub then return nil end
    local ace = _G.LibStub("AceAddon-3.0", true)
    if not ace then return nil end
    local al = ace:GetAddon("AtlasLoot", true)
    if al and al.OpenBossLoot then
        return al
    end
    return nil
end

-- Hover tooltip using our dedicated BossMapPinsTooltip
local function ShowPinTooltip(pin)
    local boss = pin.bossData
    if not boss then return end

    local t = GetTooltip()
    local anchor = (boss.x and boss.x > 0.72) and "ANCHOR_LEFT" or "ANCHOR_RIGHT"
    t:SetParent(WorldMapFrame or UIParent)
    t:SetFrameStrata("TOOLTIP")
    t:SetFrameLevel(999)
    t:SetOwner(pin, anchor)
    t:ClearLines()

    local killed = IsBossKilled(pin.mapKey, pin.bossKey)
    t:AddLine(boss.zh or boss.en or "Boss", 1, 0.82, 0)
    if boss.en and boss.en ~= "" and boss.en ~= boss.zh then
        t:AddLine(boss.en, 0.78, 0.78, 0.78)
    end
    if killed then
        t:AddLine("状态：已击杀", 1, 0.25, 0.25)
    else
        t:AddLine("状态：未击杀", 0.25, 1, 0.25)
    end
    local hasAL = GetAtlasLootAddon() ~= nil
    if pin.isCustom then
        if hasAL then
            t:AddLine("左键：查看掉落  Shift+左键：固定名称", 0.45, 0.85, 1)
            t:AddLine("右键：切红叉  Alt+右键：删除收录", 0.55, 0.55, 0.55)
        else
            t:AddLine("左键：固定名称  右键：切红叉  Alt+右键：删除收录", 0.55, 0.55, 0.55)
        end
    else
        if hasAL then
            t:AddLine("左键：查看掉落  右键：切换击杀红叉", 0.45, 0.85, 1)
            t:AddLine("Shift+左键：固定/隐藏名称", 0.55, 0.55, 0.55)
        else
            t:AddLine("左键：固定/隐藏名称  右键：切换击杀红叉", 0.55, 0.55, 0.55)
        end
    end
    t:Show()
end

local function HidePinTooltip()
    if tip then
        tip:Hide()
    end
end

local function UpdatePinVisual(pin)
    local boss = pin.bossData
    local killed = IsBossKilled(pin.mapKey, pin.bossKey)

    if boss and boss.p then
        pin.bg:Hide()
        pin.icon:SetTexture("Interface\\AddOns\\BossMapPins\\Portraits\\" .. tostring(boss.p))
        pin.icon:SetTexCoord(0, 1, 0, 1)
        pin.icon:SetWidth(24)
        pin.icon:SetHeight(24)
    else
        pin.bg:Show()
        pin.icon:SetTexture("Interface\\TargetingFrame\\UI-TargetingFrame-Skull")
        pin.icon:SetTexCoord(0, 1, 0, 1)
        pin.icon:SetWidth(19)
        pin.icon:SetHeight(19)
    end

    if killed then
        if pin.icon.SetDesaturated then
            pin.icon:SetDesaturated(1)
        end
        pin.icon:SetVertexColor(0.45, 0.45, 0.45, 0.95)
        if pin.border.SetDesaturated then
            pin.border:SetDesaturated(1)
        end
        pin.border:SetVertexColor(0.55, 0.55, 0.55, 0.95)
        pin.deadX:Show()
    else
        if pin.icon.SetDesaturated then
            pin.icon:SetDesaturated(nil)
        end
        pin.icon:SetVertexColor(1, 1, 1, 1)
        if pin.border.SetDesaturated then
            pin.border:SetDesaturated(nil)
        end
        pin.border:SetVertexColor(1, 1, 1, 1)
        pin.deadX:Hide()
    end
end

local UpdatePins

local function GetOrCreatePin(idx)
    if pins[idx] then
        return pins[idx]
    end

    local pin = CreateFrame("Button", "BossMapPin" .. idx, WorldMapButton)
    pin:SetWidth(32)
    pin:SetHeight(32)
    pin:EnableMouse(true)
    pin:RegisterForClicks("LeftButtonUp", "RightButtonUp")

    local bg = pin:CreateTexture(nil, "BACKGROUND")
    bg:SetTexture("Interface\\Minimap\\UI-Minimap-Background")
    bg:SetWidth(24)
    bg:SetHeight(24)
    bg:SetPoint("CENTER", pin, "CENTER", 0, 0)
    pin.bg = bg

    local icon = pin:CreateTexture(nil, "ARTWORK")
    icon:SetWidth(24)
    icon:SetHeight(24)
    icon:SetPoint("CENTER", pin, "CENTER", 0, 0)
    pin.icon = icon

    local border = pin:CreateTexture(nil, "OVERLAY")
    border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
    border:SetWidth(56)
    border:SetHeight(56)
    border:SetPoint("TOPLEFT", pin, "TOPLEFT", 0, 0)
    pin.border = border

    local hl = pin:CreateTexture(nil, "HIGHLIGHT")
    hl:SetTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
    hl:SetBlendMode("ADD")
    hl:SetWidth(28)
    hl:SetHeight(28)
    hl:SetPoint("CENTER", pin, "CENTER", 0, 0)

    local overlay = CreateFrame("Frame", nil, pin)
    overlay:SetAllPoints(pin)
    pin.overlay = overlay

    local deadX = overlay:CreateTexture(nil, "OVERLAY")
    deadX:SetTexture("Interface\\RaidFrame\\ReadyCheck-NotReady")
    deadX:SetWidth(19)
    deadX:SetHeight(19)
    deadX:SetPoint("BOTTOMRIGHT", overlay, "BOTTOMRIGHT", 3, -3)
    deadX:Hide()
    pin.deadX = deadX

    local labelFrame = CreateFrame("Frame", nil, overlay)
    labelFrame:SetPoint("TOP", pin, "BOTTOM", 0, -1)
    labelFrame:SetHeight(16)
    labelFrame:Hide()

    local labelBg = labelFrame:CreateTexture(nil, "BACKGROUND")
    labelBg:SetAllPoints(labelFrame)
    labelBg:SetTexture(0, 0, 0, 0.72)

    local labelText = labelFrame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    labelText:SetPoint("CENTER", labelFrame, "CENTER", 0, 0)
    labelText:SetTextColor(1, 0.92, 0.5)

    pin.labelFrame = labelFrame
    pin.labelText = labelText

    pin:SetScript("OnEnter", function(self)
        ShowPinTooltip(self)
    end)

    pin:SetScript("OnLeave", function()
        HidePinTooltip()
    end)

    pin:SetScript("OnClick", function(self, button)
        if button == "RightButton" then
            if self.isCustom and IsAltKeyDown() and self.customIndex then
                EnsureDB()
                local list = BossMapPinsGlobalDB.custom[self.mapKey]
                if list and list[self.customIndex] then
                    local removedName = list[self.customIndex].zh or "Boss"
                    table.remove(list, self.customIndex)
                    SetBossKilled(self.mapKey, self.bossKey, false)
                    HidePinTooltip()
                    UpdatePins()
                    DEFAULT_CHAT_FRAME:AddMessage("|cffffd100[BossMapPins]|r 已删除自动收录的首领：" .. removedName)
                end
                return
            end
            local killed = not IsBossKilled(self.mapKey, self.bossKey)
            SetBossKilled(self.mapKey, self.bossKey, killed)
            UpdatePinVisual(self)
            ShowPinTooltip(self)
        elseif button == "LeftButton" then
            local al = (not IsShiftKeyDown()) and GetAtlasLootAddon() or nil
            if al and self.bossData then
                local opened = al:OpenBossLoot(self.bossData.c, self.bossData.en or self.bossData.zh, self.mapKey)
                if opened then
                    HidePinTooltip()
                    return
                end
            end
            if self.labelFrame:IsShown() then
                self.labelFrame:Hide()
            else
                local text = self.bossData and (self.bossData.zh or self.bossData.en) or ""
                self.labelText:SetText(text)
                local w = self.labelText:GetStringWidth() or 60
                self.labelFrame:SetWidth(w + 10)
                self.labelFrame:Show()
            end
            ShowPinTooltip(self)
        end
    end)

    pins[idx] = pin
    return pin
end

local function HideAllPins()
    HidePinTooltip()
    for i = 1, #pins do
        pins[i]:Hide()
        pins[i].labelFrame:Hide()
    end
end

UpdatePins = function()
    if not WorldMapFrame or not WorldMapFrame:IsShown() then
        HidePinTooltip()
        return
    end
    if not WorldMapButton then
        return
    end

    local mapKey, staticList = GetCurrentWorldMapKey()
    if not mapKey then
        HideAllPins()
        return
    end

    local allEntries = GetAllBossEntriesForMap(mapKey, staticList)
    if #allEntries == 0 then
        HideAllPins()
        return
    end

    local matched = GetMatchingBosses(allEntries)
    local mapW = WorldMapButton:GetWidth()
    local mapH = WorldMapButton:GetHeight()
    if not mapW or mapW <= 0 or not mapH or mapH <= 0 then
        HideAllPins()
        return
    end

    local baseLevel = WorldMapButton:GetFrameLevel() + 15
    for i = 1, #matched do
        local entry = matched[i]
        local boss = entry.data
        local pin = GetOrCreatePin(i)

        pin.mapKey = mapKey
        pin.bossKey = entry.bossKey
        pin.customIndex = entry.customIndex
        pin.isCustom = entry.isCustom
        pin.bossData = boss

        pin:SetFrameLevel(baseLevel)
        pin.overlay:SetFrameLevel(baseLevel + 2)
        pin.labelFrame:SetFrameLevel(baseLevel + 3)

        pin:ClearAllPoints()
        pin:SetPoint("CENTER", WorldMapButton, "TOPLEFT", boss.x * mapW, -boss.y * mapH)
        pin.labelFrame:Hide()

        UpdatePinVisual(pin)
        pin:Show()
    end

    for i = #matched + 1, #pins do
        pins[i]:Hide()
        pins[i].labelFrame:Hide()
    end
end

-- Track active dungeon so combat log matching works even when WorldMapFrame is closed
local function RefreshActiveInstance()
    EnsureDB()
    local inInst, instType = IsInInstance()
    if inInst and (instType == "party" or instType == "raid") then
        local mapKey = nil
        if not (WorldMapFrame and WorldMapFrame:IsShown()) then
            SetMapToCurrentZone()
            mapKey = GetCurrentWorldMapKey()
        else
            mapKey = GetCurrentWorldMapKey()
        end

        if mapKey then
            local isNewRun = pendingRunReset or (BossMapPinsDB.lastInstance and BossMapPinsDB.lastInstance ~= mapKey)
            if isNewRun then
                BossMapPinsDB.kills = {}
                BossMapPinsDB.subKills = {}
                pendingRunReset = false
            end
            BossMapPinsDB.lastInstance = mapKey
            activeInstanceKey = mapKey
            if GetNumPartyMembers() > 0 or GetNumRaidMembers() > 0 then
                wasInGroupInInstance = true
            end
            if WorldMapFrame and WorldMapFrame:IsShown() then
                UpdatePins()
            end
        end
    else
        -- Only mark next run fresh if player was in a group/LFG run and has now left the group while alive
        if activeInstanceKey and wasInGroupInInstance and (not UnitIsDeadOrGhost("player")) and GetNumPartyMembers() == 0 and GetNumRaidMembers() == 0 then
            pendingRunReset = true
            wasInGroupInInstance = false
        end
        activeInstanceKey = nil
    end
end

local function RecordStaticKillHit(mapKey, bossIndex, uniqueTag)
    local b = BossData[mapKey] and BossData[mapKey][bossIndex]
    if not b or IsBossKilled(mapKey, bossIndex) then
        return false
    end
    local required = b.req or 1
    if required <= 1 then
        SetBossKilled(mapKey, bossIndex, true)
        return true
    end
    local id = GetBossId(mapKey, bossIndex)
    BossMapPinsDB.subKills[id] = BossMapPinsDB.subKills[id] or {}
    BossMapPinsDB.subKills[id][uniqueTag] = true
    local count = 0
    for _ in pairs(BossMapPinsDB.subKills[id]) do
        count = count + 1
    end
    if count >= required then
        SetBossKilled(mapKey, bossIndex, true)
        return true
    end
    return false
end

-- Combat log boss death matching (Priority 1: static NPC ID, Priority 2: custom auto-recorded NPC ID, Priority 3: auto-discover new custom boss, Priority 4: name fallback for ID-less entries only)
local function CheckBossDeath(destGUID, destName)
    local id1, id2 = GetNPCIDsFromGUID(destGUID)
    if not id1 and not id2 then
        return -- Ignore players, pets, totems, etc.
    end

    EnsureDB()
    local mapKey = activeInstanceKey
    local updated = false
    local matchedById = false

    -- Priority 1: Static Data.lua BossByNPCID (immune to zhCN/enUS translation differences)
    for pass = 1, 2 do
        local cid = (pass == 1) and id1 or id2
        if cid and BossByNPCID[cid] then
            local entries = BossByNPCID[cid]
            for i = 1, #entries do
                local e = entries[i]
                if (not mapKey) or (e.mapKey == mapKey) then
                    matchedById = true
                    if RecordStaticKillHit(e.mapKey, e.index, "cid:" .. tostring(cid)) then
                        updated = true
                    end
                end
            end
            if not matchedById and #entries == 1 then
                local inInst, instType = IsInInstance()
                if inInst and (instType == "party" or instType == "raid") then
                    local e = entries[1]
                    matchedById = true
                    if RecordStaticKillHit(e.mapKey, e.index, "cid:" .. tostring(cid)) then
                        updated = true
                    end
                end
            end
            if matchedById then break end
        end
    end

    -- Priority 2: Already auto-recorded custom bosses (account-wide BossMapPinsGlobalDB.custom)
    if (not matchedById) and (id1 or id2) then
        local targetMap = mapKey
        if targetMap and BossMapPinsGlobalDB.custom[targetMap] then
            local clist = BossMapPinsGlobalDB.custom[targetMap]
            for i = 1, #clist do
                local cb = clist[i]
                if (id1 and cb.c == id1) or (id2 and cb.c == id2) or (destName and cb.zh == destName) then
                    local bKey = "c" .. tostring(cb.c or i)
                    -- Refine coordinates on death if previously unconfirmed
                    if not cb.confirmed then
                        AutoRecordCustomBoss(cb.c, destName or cb.zh, true)
                    end
                    SetBossKilled(targetMap, bKey, true)
                    matchedById = true
                    updated = true
                    break
                end
            end
        end
    end

    -- Priority 3: Auto-discover & record new custom Ascension boss on kill (if seen as worldboss/?? or in KnownCustomBossIDs)
    if not matchedById then
        local cid = id1 or id2
        if cid and (seenCustomBosses[cid] or KnownCustomBossIDs[cid] or (id2 and (seenCustomBosses[id2] or KnownCustomBossIDs[id2]))) then
            local bName = destName or seenCustomBosses[cid] or (id2 and seenCustomBosses[id2])
            local recMap, recKey = AutoRecordCustomBoss(cid, bName, true)
            if recMap and recKey then
                SetBossKilled(recMap, recKey, true)
                matchedById = true
                updated = true
            end
        end
    end

    -- Priority 4: Fallback name matching ONLY for static bosses without an NPC ID
    if (not matchedById) and destName and destName ~= "" and mapKey and BossData[mapKey] then
        local bosses = BossData[mapKey]
        for i = 1, #bosses do
            local b = bosses[i]
            if (not b.c) and (not IsBossKilled(mapKey, i)) then
                if destName == b.zh or destName == b.en then
                    SetBossKilled(mapKey, i, true)
                    updated = true
                elseif b.u then
                    for j = 1, #b.u do
                        if destName == b.u[j] then
                            if RecordStaticKillHit(mapKey, i, "name:" .. destName) then
                                updated = true
                            end
                            break
                        end
                    end
                end
            end
        end
    end

    if updated and WorldMapFrame and WorldMapFrame:IsShown() then
        UpdatePins()
    end
end

-- Event frame (instance-only events are registered ONLY inside dungeons/raids for zero city/open-world overhead)
local eventFrame = CreateFrame("Frame")
eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
eventFrame:RegisterEvent("ZONE_CHANGED_NEW_AREA")
eventFrame:RegisterEvent("WORLD_MAP_UPDATE")
eventFrame:RegisterEvent("CHAT_MSG_SYSTEM")
eventFrame:RegisterEvent("LFG_PROPOSAL_SUCCEEDED")
eventFrame:RegisterEvent("PARTY_MEMBERS_CHANGED")

local instanceEventsRegistered = false
local function SetInstanceEventsEnabled(enabled)
    if enabled and not instanceEventsRegistered then
        eventFrame:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
        eventFrame:RegisterEvent("PLAYER_TARGET_CHANGED")
        eventFrame:RegisterEvent("UPDATE_MOUSEOVER_UNIT")
        eventFrame:RegisterEvent("PLAYER_REGEN_DISABLED")
        instanceEventsRegistered = true
    elseif (not enabled) and instanceEventsRegistered then
        eventFrame:UnregisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
        eventFrame:UnregisterEvent("PLAYER_TARGET_CHANGED")
        eventFrame:UnregisterEvent("UPDATE_MOUSEOVER_UNIT")
        eventFrame:UnregisterEvent("PLAYER_REGEN_DISABLED")
        instanceEventsRegistered = false
    end
end

eventFrame:SetScript("OnEvent", function(self, event, ...)
    if event == "ADDON_LOADED" then
        local addonName = ...
        if addonName == "BossMapPins" then
            EnsureDB()
            if WorldMapFrame then
                WorldMapFrame:HookScript("OnShow", UpdatePins)
                WorldMapFrame:HookScript("OnHide", HidePinTooltip)
            end
            if WorldMapButton then
                WorldMapButton:HookScript("OnSizeChanged", UpdatePins)
            end
            if WorldMapFrame_UpdateMap then
                hooksecurefunc("WorldMapFrame_UpdateMap", UpdatePins)
            end
        end
    elseif event == "PLAYER_ENTERING_WORLD" or event == "ZONE_CHANGED_NEW_AREA" then
        RefreshActiveInstance()
        local inInst, instType = IsInInstance()
        SetInstanceEventsEnabled(inInst and (instType == "party" or instType == "raid"))
    elseif event == "WORLD_MAP_UPDATE" then
        UpdatePins()
    elseif event == "PLAYER_TARGET_CHANGED" then
        ScanUnitForCustomBoss("target")
    elseif event == "UPDATE_MOUSEOVER_UNIT" then
        ScanUnitForCustomBoss("mouseover")
    elseif event == "PLAYER_REGEN_DISABLED" then
        ScanUnitForCustomBoss("target")
        ScanUnitForCustomBoss("boss1")
        ScanUnitForCustomBoss("boss2")
        ScanUnitForCustomBoss("boss3")
        ScanUnitForCustomBoss("boss4")
    elseif event == "COMBAT_LOG_EVENT_UNFILTERED" then
        local _, subEvent, _, _, _, destGUID, destName = ...
        if subEvent == "UNIT_DIED" or subEvent == "PARTY_KILL" then
            CheckBossDeath(destGUID, destName)
        end
    elseif event == "LFG_PROPOSAL_SUCCEEDED" then
        -- Accepted a new LFG dungeon queue: clear previous run's Red X even if it's the same dungeon
        pendingRunReset = true
        wasInGroupInInstance = false
    elseif event == "PARTY_MEMBERS_CHANGED" then
        local inInst, instType = IsInInstance()
        if inInst and (instType == "party" or instType == "raid") then
            if GetNumPartyMembers() > 0 or GetNumRaidMembers() > 0 then
                wasInGroupInInstance = true
            end
        elseif wasInGroupInInstance and (not UnitIsDeadOrGhost("player")) and GetNumPartyMembers() == 0 and GetNumRaidMembers() == 0 then
            -- Left a group/LFG run while outside instance: next entry starts fresh
            pendingRunReset = true
            wasInGroupInInstance = false
        end
    elseif event == "CHAT_MSG_SYSTEM" then
        local msg = ...
        if msg and (string.find(msg, "已被重置") or string.find(msg, "has been reset")) then
            EnsureDB()
            BossMapPinsDB.kills = {}
            BossMapPinsDB.subKills = {}
            if WorldMapFrame and WorldMapFrame:IsShown() then
                UpdatePins()
            end
        end
    end
end)

-- Public read-only API for AtlasLoot map integration (portraits & kill status)
local function NormalizeLookupName(name)
    if type(name) ~= "string" then return nil end
    local s = name:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
    s = s:gsub("%s*<[^>]+>", "")
    s = s:gsub("%s*%b()", "")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    return string.lower(s)
end

BossMapPinsAPI = BossMapPinsAPI or {}
function BossMapPinsAPI.FindBossInfo(mapName, bossName)
    local target = NormalizeLookupName(bossName)
    if not target or target == "" then return nil end

    local function matchInMap(mKey, list)
        if not list then return nil end
        for idx = 1, #list do
            local entry = list[idx]
            local enNorm = NormalizeLookupName(entry.en)
            local zhNorm = NormalizeLookupName(entry.zh)
            local matched = (enNorm and (enNorm == target or enNorm:find(target, 1, true) or target:find(enNorm, 1, true)))
                or (zhNorm and zhNorm == target)
            if not matched and type(entry.u) == "table" then
                for j = 1, #entry.u do
                    local uNorm = NormalizeLookupName(entry.u[j])
                    if uNorm and uNorm == target then
                        matched = true
                        break
                    end
                end
            end
            if matched then
                return {
                    portrait = entry.p,
                    npcID = entry.c,
                    killed = IsBossKilled(mKey, idx),
                    mapKey = mKey,
                    bossKey = idx,
                    zh = entry.zh,
                    en = entry.en,
                }
            end
        end
        return nil
    end

    if mapName and mapName ~= "" then
        local lower = BossDataLower[string.lower(mapName)]
        if lower then
            local hit = matchInMap(lower.key, lower.list)
            if hit then return hit end
        end
    end

    -- Exact name fallback across all maps (handles AtlasLoot mapName aliases like AhnQiraj / TempleofAQ)
    for mKey, list in pairs(BossData) do
        for idx = 1, #list do
            local entry = list[idx]
            local enNorm = NormalizeLookupName(entry.en)
            local zhNorm = NormalizeLookupName(entry.zh)
            if (enNorm and enNorm == target) or (zhNorm and zhNorm == target) then
                return {
                    portrait = entry.p,
                    npcID = entry.c,
                    killed = IsBossKilled(mKey, idx),
                    mapKey = mKey,
                    bossKey = idx,
                    zh = entry.zh,
                    en = entry.en,
                }
            end
        end
    end

    return nil
end

-- Minimal slash command: /bmp reset
SLASH_BOSSMAPPINS1 = "/bmp"
SlashCmdList["BOSSMAPPINS"] = function(msg)
    msg = string.lower((msg or ""):match("^%s*(.-)%s*$") or "")
    if msg == "reset" then
        EnsureDB()
        BossMapPinsDB.kills = {}
        BossMapPinsDB.subKills = {}
        if WorldMapFrame and WorldMapFrame:IsShown() then
            UpdatePins()
        end
        DEFAULT_CHAT_FRAME:AddMessage("|cffffd100[BossMapPins]|r 已清空所有 Boss 击杀红叉记录。")
    else
        DEFAULT_CHAT_FRAME:AddMessage("|cffffd100[BossMapPins]|r |cff00ff00/bmp reset|r 清空红叉；自制副本首领会自动收录（地图悬停看名字，左键固定名称，右键切红叉，Alt+右键删误录）。")
    end
end

-- ForeverHelper – Cesty (4.12.2026): lodě, vzducholodě a tramvaj.
--   * mapa světa: ikonka u každého přístavu, v popisku kam jede (data TData.lua z OneForAll, travel/vendor_ofa.py)
--   * u přístavu (do ~40 yd): nápis nahoře uprostřed „Loď -> Theramore Isle, Dustwallow Marsh“
--   * časy odjezdů ne (uživatel 4.12.: nechce se kvůli tomu vozit, stačí vědět, kam to jede)
-- Jen ukazuje, nic nedělá samo.

local tx, pc = FH.tx, FH.pc
local T = {}
FHTravel = T   -- pro testy a /dump

local DB
T.NEAR = 40            -- yd: tak blízko přístavu se ukáže nápis
T.NEAR_MAP = 0.012     -- totéž v jednotkách mapy, když klient neumí převést na yardy
T.TICK = 1             -- s
T.ICON_SIZE = 22
local ASSET = "Interface\\AddOns\\ForeverHelper\\Travel\\"
local ICON = { ship = ASSET .. "landmark_ship", air = ASSET .. "landmark_zeppelin",
               zeppelin = ASSET .. "landmark_zeppelin", tram = ASSET .. "landmark_tram" }
local KIND = { ship = "Loď", air = "Vzducholoď", zeppelin = "Zeppelin", tram = "Tramvaj" }
local SIDE = { A = "Aliance", H = "Horda" }

local function myLetter()
  local f = pc(UnitFactionGroup, "player")
  return f == "Horde" and "H" or f == "Alliance" and "A" or nil
end

-- přístavy podle mapy: [uiMapID] = { {kind, x, y (0..1), sides, dest = {…}, mine}, … }
function T.Index()
  if T.byMap then return T.byMap end
  local by, me = {}, myLetter()
  for _, d in ipairs(_G.FHTravelData or {}) do
    local e = { kind = d[1], map = d[2], x = d[3] / 100, y = d[4] / 100, sides = d[5], dest = {} }
    for i = 6, #d do e.dest[#e.dest + 1] = d[i] end
    e.mine = not me or e.sides:find(me, 1, true) ~= nil
    by[e.map] = by[e.map] or {}
    table.insert(by[e.map], e)
  end
  T.byMap = by
  return by
end

function T.Lines(e)   -- řádky popisku / nápisu
  local l = {}
  for _, d in ipairs(e.dest) do l[#l + 1] = "-> " .. d end
  if not e.mine then l[#l + 1] = "|cffff6060jen " .. (SIDE[e.sides] or e.sides) .. "|r" end
  return l
end

-- loď se 2 cíli = jedna loď s mezizastávkou (Menethil -> Southshore -> Auberdine); věž zeppelinů = 2 linky
function T.Title(e)
  local multi = #e.dest > 1 and (e.kind == "zeppelin" and " (víc linek)" or " (víc zastávek)") or ""
  return (KIND[e.kind] or "?") .. multi
end

-- ===== vzdálenost =====
function T.Yards(map, x1, y1, x2, y2)
  if C_Map and C_Map.GetWorldPosFromMapPos and CreateVector2D then
    local ok1, c1, w1 = pcall(C_Map.GetWorldPosFromMapPos, map, CreateVector2D(x1, y1))
    local ok2, c2, w2 = pcall(C_Map.GetWorldPosFromMapPos, map, CreateVector2D(x2, y2))
    if ok1 and ok2 and w1 and w2 and c1 == c2 and w1.GetXY then
      local ax, ay = w1:GetXY()
      local bx, by = w2:GetXY()
      return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2)
    end
  end
  return nil
end

-- nejbližší přístav do T.NEAR (nil = žádný)
function T.Nearest()
  local map = C_Map and pc(C_Map.GetBestMapForUnit, "player")
  local pos = map and pc(C_Map.GetPlayerMapPosition, map, "player")
  if not pos then return nil end
  local px, py = pos.x, pos.y
  if pos.GetXY then px, py = pos:GetXY() end
  if not (px and py) then return nil end
  local best, bestD
  for _, e in ipairs(T.Index()[map] or {}) do
    local yd = T.Yards(map, px, py, e.x, e.y)
    local md = math.sqrt((px - e.x) ^ 2 + (py - e.y) ^ 2)
    local ok = (yd and yd <= T.NEAR) or (not yd and md <= T.NEAR_MAP)
    local d = yd or md * 1000
    if ok and (not bestD or d < bestD) then best, bestD = e, d end
  end
  return best
end

-- ===== nápis u přístavu =====
function T.BuildBanner()
  if T.banner then return end
  local f = CreateFrame("Frame", "FHTravelBanner", UIParent)
  f:SetSize(520, 70)
  f:SetPoint("TOP", UIParent, "TOP", 0, -110)
  pcall(f.EnableMouse, f, false)
  f.icon = f:CreateTexture(nil, "ARTWORK")
  f.icon:SetSize(36, 36)
  f.icon:SetPoint("TOPLEFT", 0, 0)
  f.title = f:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
  f.title:SetPoint("TOPLEFT", f.icon, "TOPRIGHT", 8, -2)
  f.title:SetPoint("RIGHT", 0, 0)
  pcall(f.title.SetJustifyH, f.title, "LEFT")
  f.text = f:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
  f.text:SetPoint("TOPLEFT", f.title, "BOTTOMLEFT", 0, -4)
  f.text:SetPoint("RIGHT", 0, 0)
  pcall(f.text.SetJustifyH, f.text, "LEFT")
  f:Hide()
  T.banner = f
end

function T.UpdateBanner()
  if not T.banner then return end
  local e = not (DB and DB.noBanner) and T.Nearest() or nil
  T.near = e
  if not e then T.banner:Hide() return end
  T.banner.icon:SetTexture(ICON[e.kind])
  T.banner.title:SetText(tx(T.Title(e)))
  T.banner.text:SetText(tx(table.concat(T.Lines(e), "\n")))
  T.banner:Show()
end

-- ===== mapa světa =====
local pool, used = {}, 0
local function pinEnter(pin)
  local e = pin.entry
  if not (e and GameTooltip) then return end
  GameTooltip:SetOwner(pin, "ANCHOR_RIGHT")
  GameTooltip:AddLine(tx(T.Title(e)), 1, 0.82, 0.2)
  for _, l in ipairs(T.Lines(e)) do GameTooltip:AddLine(tx(l), 1, 1, 1) end
  GameTooltip:Show()
end
local function pinLeave() if GameTooltip then GameTooltip:Hide() end end

function T.MapRefresh()
  for i = 1, used do pool[i]:Hide(); pool[i].entry = nil end
  used = 0
  local W = _G.WorldMapFrame
  if not (W and W:IsShown()) or (DB and DB.noMap) then return end
  local map = W.GetMapID and W:GetMapID()
  local list = map and T.Index()[map]
  local child = W.ScrollContainer and W.ScrollContainer.Child
  if not (list and child) then return end
  local w, h = child:GetWidth(), child:GetHeight()
  if not (w and h and w > 0 and h > 0) then return end
  local scale = 1
  local sc = W.ScrollContainer
  if sc.GetCanvasScale then scale = 1 / math.max(0.1, sc:GetCanvasScale() or 1) end
  -- nad vlastními ikonkami mapy (OneForAll: úroveň jen číst, ne se ptát správce úrovní – taint)
  local level = math.min((child:GetFrameLevel() or 1) + 2100, 9000)
  for _, e in ipairs(list) do
    used = used + 1
    local pin = pool[used]
    if not pin then
      pin = CreateFrame("Frame", nil, child)
      pin.tex = pin:CreateTexture(nil, "OVERLAY")
      pin.tex:SetAllPoints()
      pcall(pin.EnableMouse, pin, true)
      pin:SetScript("OnEnter", pinEnter)
      pin:SetScript("OnLeave", pinLeave)
      pool[used] = pin
    end
    pin.entry = e
    pin:SetParent(child)
    pcall(pin.SetFrameLevel, pin, level)
    pin:SetSize(T.ICON_SIZE * scale, T.ICON_SIZE * scale)
    pin:ClearAllPoints()
    pin:SetPoint("CENTER", child, "TOPLEFT", e.x * w, -e.y * h)
    pin.tex:SetTexture(ICON[e.kind])
    pcall(pin.tex.SetDesaturated, pin.tex, not e.mine)
    pin:Show()
  end
end

function T.HookMap()
  local W = _G.WorldMapFrame
  if T.hooked or not W then return end
  T.hooked = true
  pcall(W.HookScript, W, "OnShow", function() T.MapRefresh() end)
  pcall(W.HookScript, W, "OnHide", function() T.MapRefresh() end)
  if hooksecurefunc then
    pcall(hooksecurefunc, W, "OnMapChanged", function() T.MapRefresh() end)
    local sc = W.ScrollContainer
    if sc then pcall(hooksecurefunc, sc, "SetZoomTarget", function() T.MapRefresh() end) end
  end
end

-- ===== události =====
local ev = CreateFrame("Frame")
local acc = 0
ev:SetScript("OnUpdate", function(_, el)
  acc = acc + (el or 0)
  if acc >= T.TICK then acc = 0; pcall(T.UpdateBanner) end
end)
pcall(ev.RegisterEvent, ev, "ADDON_LOADED")
pcall(ev.RegisterEvent, ev, "PLAYER_LOGIN")
ev:SetScript("OnEvent", function(_, event, a1)
  if event == "ADDON_LOADED" then
    if a1 ~= "ForeverHelper" then return end
    FHTravelDB = FHTravelDB or {}
    DB = FHTravelDB
    T.DB = DB
    T.BuildBanner()
    T.HookMap()
  elseif event == "PLAYER_LOGIN" then
    T.byMap = nil   -- frakce je známá až po přihlášení
    T.HookMap()
  end
end)

-- /fhcesty mapa | napis  (zapnout / vypnout)
SLASH_FHTRAVEL1 = "/fhcesty"
SlashCmdList = SlashCmdList or {}
SlashCmdList.FHTRAVEL = function(msg)
  if not DB then return end
  msg = (msg or ""):lower()
  if msg == "mapa" then DB.noMap = (not DB.noMap) or nil; T.MapRefresh()
  elseif msg == "napis" or msg == "nápis" then DB.noBanner = (not DB.noBanner) or nil; T.UpdateBanner() end
  if DEFAULT_CHAT_FRAME then
    DEFAULT_CHAT_FRAME:AddMessage(tx("|cff33ff99ForeverHelper|r: Cesty – ikonky na mapě " .. (DB.noMap and "vypnuté" or "zapnuté")
      .. ", nápis u přístavu " .. (DB.noBanner and "vypnutý" or "zapnutý") .. " (/fhcesty mapa | napis)"))
  end
end

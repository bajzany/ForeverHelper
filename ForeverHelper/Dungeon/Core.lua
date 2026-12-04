-- ForeverHelper – Dungeony (4.12.2026): záložka v hlavním okně (FHHub). Seznam dungeonů podle úrovně, mapa s bossy
-- (kliknutím na bosse jeho loot), loot se šancí na drop a štítkem „+X % slot“ z hodnocení výbavy (AH modul).
-- Data: DData.lua z OneForAll (dungeon/vendor_ofa.py); kreslení mapy podle OneForAll UI/DungeonMap.lua (GPL):
-- místnosti = obrázky minimapy hry (fileID), u některých map venkovní čtverce + vlastní obrázky přes masku.
-- V dungeonu se otevře rovnou ten, ve kterém jsi.

local tx, pc = FH.tx, FH.pc
local D = {}
FHDungeon = D
local S = { sel = nil, boss = 1, off = 0, lootOff = 0, zoom = 1, ox = 0, oy = 0 }
D.S = S
local DB
local ASSET = "Interface\\AddOns\\ForeverHelper\\Dungeon\\"
local ROWS, LOOT_ROWS = 16, 11
local TILE = 1600 / 3
local MIN_ZOOM, MAX_ZOOM = 1, 6

local function list() return (FHDungeonData and FHDungeonData.list) or {} end
local function myLevel() return pc(UnitLevel, "player") or 1 end

-- ===== výběr =====
function D.Visible()
  local out, L = {}, myLevel()
  for i, e in ipairs(list()) do
    if not (DB and DB.mine) or (L >= e.lo - 3 and L <= e.hi + 2) then out[#out + 1] = i end
  end
  return out
end

function D.LevelColor(e)
  local L = myLevel()
  if L < e.lo - 3 then return "|cffff5050" end   -- moc těžký
  if L > e.hi then return "|cff909090" end        -- už nic nedá
  return "|cff40ff40"
end

-- dungeon, ve kterém právě jsem (GetInstanceInfo: jméno, typ, …, 8. = ID mapy instance)
function D.Current()
  if not GetInstanceInfo then return nil end
  local ok, name, kind, _, _, _, _, _, iid = pcall(GetInstanceInfo)
  if not ok or not (kind == "party" or kind == "raid") then return nil end
  local first
  for i, e in ipairs(list()) do
    if e.name == name then return i end
    if iid and e.map and e.map.map == iid then
      if DB and DB.last == i then return i end
      first = first or i
    end
  end
  return first
end

function D.Select(i, boss)
  if not list()[i] then return end
  S.sel, S.boss, S.lootOff = i, boss or 1, 0
  S.zoom, S.ox, S.oy = 1, 0, 0
  if DB then DB.last = i end
  D.Refresh(true)
end

function D.SelectBoss(b)
  local e = list()[S.sel]
  if not e then return end
  local n = #e.bosses + (e.trash and 1 or 0)
  if n == 0 then return end
  S.boss = ((b - 1) % n) + 1
  S.lootOff = 0
  D.Refresh(false)
end

-- loot vybraného bosse (poslední „boss“ = trash)
function D.Loot(e)
  e = e or list()[S.sel]
  if not e then return {}, "" end
  local b = e.bosses[S.boss]
  if b then return b.loot or {}, b.name, b end
  if e.trash then return e.trash, "Trash (běžní nepřátelé)" end
  return {}, ""
end

-- štítek z hodnocení výbavy: „+12 % pás“ / „horší“ / „nenosíš“ (nil = nevím)
function D.GearTag(id)
  if not (AHAdvisor_GearUpgrade and AHAdvisor_GearTag and UnitGUID) then return nil end
  local up = pc(AHAdvisor_GearUpgrade, id, UnitGUID("player"))
  if up == nil and C_Item and C_Item.RequestLoadItemDataByID then pc(C_Item.RequestLoadItemDataByID, id) end
  return up and pc(AHAdvisor_GearTag, up) or nil
end

-- ===== UI =====
local U = {}
D.U = U

local function fs(parent, font, w)
  local f = parent:CreateFontString(nil, "OVERLAY", font or "FHFontHighlight")
  if w then f:SetWidth(w) end
  pcall(f.SetJustifyH, f, "LEFT")
  return f
end

local TURNS = {
  [0] = { 0, 0, 0, 1, 1, 0, 1, 1 }, [1] = { 1, 0, 0, 0, 1, 1, 0, 1 },
  [2] = { 1, 1, 1, 0, 0, 1, 0, 0 }, [3] = { 0, 1, 1, 1, 0, 0, 1, 0 },
}
local function quarterTurn(angle)
  local q = (angle or 0) / (math.pi / 2)
  local n = math.floor(q + 0.5)
  if math.abs(q - n) * 90 > 0.5 then return nil end
  return n % 4
end

function D.Build(pane)
  local btn = FHHub.Button
  U.pane = pane
  -- ---- seznam vlevo ----
  U.filter = btn(pane, "", 270, 34, function()
    DB.mine = (not DB.mine) or nil
    S.off = 0
    D.Refresh(false)
  end, "FHFontNormal")
  U.filter:SetPoint("TOPLEFT", 12, -8)
  U.rows = {}
  for r = 1, ROWS do
    local b = CreateFrame("Button", nil, pane)
    b:SetSize(270, 32)
    b:SetPoint("TOPLEFT", 12, -48 - (r - 1) * 34)
    local bg = b:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(1, 1, 1, 0.04)
    b.bg = bg
    local hl = b:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 0.8, 0.3, 0.15)
    b.text = fs(b, "FHFontHighlightSmall", 262)
    b.text:SetPoint("LEFT", 6, 0)
    b:SetScript("OnClick", function(self) if self.idx then D.Select(self.idx) end end)
    U.rows[r] = b
  end
  local function scroll(d)
    local n = #D.Visible()
    S.off = math.max(0, math.min(math.max(0, n - ROWS), S.off + d))
    D.Refresh(false)
  end
  U.up = btn(pane, "Nahoru", 132, 34, function() scroll(-ROWS + 2) end, "FHFontNormal")
  U.up:SetPoint("TOPLEFT", 12, -48 - ROWS * 34 - 6)
  U.down = btn(pane, "Dolů", 132, 34, function() scroll(ROWS - 2) end, "FHFontNormal")
  U.down:SetPoint("LEFT", U.up, "RIGHT", 6, 0)
  pcall(pane.EnableMouseWheel, pane, true)
  pane:SetScript("OnMouseWheel", function(_, d) scroll(d > 0 and -3 or 3) end)

  -- ---- mapa uprostřed ----
  local vp = CreateFrame("Frame", nil, pane)
  vp:SetPoint("TOPLEFT", 296, -8)
  vp:SetSize(600, 590)
  pcall(vp.SetClipsChildren, vp, true)
  pcall(vp.EnableMouse, vp, true)
  pcall(vp.EnableMouseWheel, vp, true)
  local vbg = vp:CreateTexture(nil, "BACKGROUND")
  vbg:SetAllPoints()
  vbg:SetColorTexture(0.015, 0.015, 0.02, 1)
  U.vp = vp
  U.canvas = CreateFrame("Frame", nil, vp)
  U.canvas:SetAllPoints()
  U.pinLayer = CreateFrame("Frame", nil, vp)
  U.pinLayer:SetAllPoints()
  pcall(U.pinLayer.SetFrameLevel, U.pinLayer, (U.canvas:GetFrameLevel() or 1) + 5)
  U.note = fs(vp, "FHFontHighlightSmall", 560)
  U.note:SetPoint("TOPLEFT", 12, -10)
  U.tex, U.pins, U.items, U.bossBtns = {}, {}, {}, {}
  vp:SetScript("OnMouseWheel", function(_, d) D.Zoom(d > 0 and 1.25 or 0.8) end)
  -- tažení myší / dotykem (OnUpdate jen mezi stiskem a puštěním)
  local drag = {}
  local function dragUpdate()
    local cx, cy = GetCursorPosition()
    S.ox = drag.ox + (cx - drag.x) / drag.s
    S.oy = drag.oy + (cy - drag.y) / drag.s
    D.Layout()
  end
  vp:SetScript("OnMouseDown", function(self, b)
    if b ~= "LeftButton" or not GetCursorPosition then return end
    drag.x, drag.y = GetCursorPosition()
    drag.ox, drag.oy, drag.s = S.ox, S.oy, self:GetEffectiveScale() or 1
    self:SetScript("OnUpdate", dragUpdate)
  end)
  vp:SetScript("OnMouseUp", function(self) self:SetScript("OnUpdate", nil) end)
  vp:SetScript("OnHide", function(self) self:SetScript("OnUpdate", nil) end)
  -- ovládání mapy tlačítky (ovladač: kolečko ani tažení nemá)
  local ctl = {
    { "-", function() D.Zoom(0.8) end }, { "+", function() D.Zoom(1.25) end },
    { "Celá", function() S.zoom, S.ox, S.oy = 1, 0, 0; D.Layout() end, 80 },
    { "<", function() D.Pan(1, 0) end }, { "^", function() D.Pan(0, -1) end },
    { "v", function() D.Pan(0, 1) end }, { ">", function() D.Pan(-1, 0) end },
  }
  local prev
  for _, c in ipairs(ctl) do
    local b = btn(pane, c[1], c[3] or 50, 34, c[2], "FHFontNormal")
    if prev then b:SetPoint("LEFT", prev, "RIGHT", 4, 0) else b:SetPoint("TOPLEFT", vp, "BOTTOMLEFT", 0, -6) end
    prev = b
  end
  U.hint = fs(pane, "FHFontDisableSmall", 230)
  U.hint:SetPoint("LEFT", prev, "RIGHT", 10, 0)
  U.hint:SetText(tx("klik na bosse = jeho loot"))

  -- ---- vpravo: dungeon, boss, loot ----
  local R = 908
  U.name = fs(pane, "FHFontNormalLarge", 360)
  U.name:SetPoint("TOPLEFT", R, -10)
  U.info = fs(pane, "FHFontHighlightSmall", 360)
  U.info:SetPoint("TOPLEFT", R, -36)
  U.prevBoss = btn(pane, "<", 44, 34, function() D.SelectBoss(S.boss - 1) end, "FHFontNormal")
  U.prevBoss:SetPoint("TOPLEFT", R, -62)
  U.nextBoss = btn(pane, ">", 44, 34, function() D.SelectBoss(S.boss + 1) end, "FHFontNormal")
  U.nextBoss:SetPoint("TOPLEFT", R + 316, -62)
  U.boss = fs(pane, "FHFontNormal", 260)
  U.boss:SetPoint("LEFT", U.prevBoss, "RIGHT", 8, 0)
  U.desc = fs(pane, "FHFontDisableSmall", 360)
  U.desc:SetPoint("TOPLEFT", R, -102)
  U.loot = {}
  for r = 1, LOOT_ROWS do
    local b = CreateFrame("Button", nil, pane)
    b:SetSize(360, 42)
    b:SetPoint("TOPLEFT", R, -136 - (r - 1) * 44)
    local hl = b:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 0.8, 0.3, 0.12)
    b.icon = b:CreateTexture(nil, "ARTWORK")
    b.icon:SetSize(36, 36)
    b.icon:SetPoint("LEFT", 2, 0)
    b.name = fs(b, "FHFontNormalSmall", 312)
    b.name:SetPoint("TOPLEFT", b.icon, "TOPRIGHT", 8, 0)
    b.sub = fs(b, "FHFontHighlightSmall", 312)
    b.sub:SetPoint("TOPLEFT", b.name, "BOTTOMLEFT", 0, -3)
    b:SetScript("OnEnter", function(self)
      if not (self.id and GameTooltip) then return end
      GameTooltip:SetOwner(self, "ANCHOR_LEFT")
      if not pcall(GameTooltip.SetItemByID, GameTooltip, self.id) then GameTooltip:AddLine(self.label or "?") end
      GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
    b:SetScript("OnClick", function(self)
      -- Shift+klik: odkaz na předmět do chatu
      if self.id and IsShiftKeyDown and IsShiftKeyDown() and ChatEdit_InsertLink and C_Item and C_Item.GetItemInfo then
        local _, link = pc(C_Item.GetItemInfo, self.id)
        if link then pc(ChatEdit_InsertLink, link) end
      end
    end)
    U.loot[r] = b
  end
  local function lscroll(d)
    local n = #(D.Loot())
    S.lootOff = math.max(0, math.min(math.max(0, n - LOOT_ROWS), S.lootOff + d))
    D.Refresh(false)
  end
  U.lootUp = btn(pane, "Předchozí", 120, 30, function() lscroll(-(LOOT_ROWS - 1)) end, "FHFontNormal")
  U.lootUp:SetPoint("TOPLEFT", R, -136 - LOOT_ROWS * 44 - 2)
  U.lootDown = btn(pane, "Další předměty", 160, 30, function() lscroll(LOOT_ROWS - 1) end, "FHFontNormal")
  U.lootDown:SetPoint("LEFT", U.lootUp, "RIGHT", 6, 0)
end

-- ===== mapa =====
function D.Zoom(f)
  S.zoom = math.max(MIN_ZOOM, math.min(MAX_ZOOM, S.zoom * f))
  if S.zoom == MIN_ZOOM then S.ox, S.oy = 0, 0 end
  D.Layout()
end
function D.Pan(dx, dy)
  local step = 120
  S.ox, S.oy = S.ox + dx * step, S.oy - dy * step
  D.Layout()
end

-- rozměr okna mapy (před prvním vykreslením může chybět -> výchozí)
local function vpSize()
  local w, h = U.vp:GetWidth(), U.vp:GetHeight()
  if type(w) ~= "number" or w < 10 then w = 600 end
  if type(h) ~= "number" or h < 10 then h = 590 end
  return w, h
end

local function baseK(m)
  local b = m.bounds
  local w, h = vpSize()
  return math.min(w / (b[3] - b[1]), h / (b[4] - b[2])) * 0.94
end
local function toScreen(m, u, v, k)
  local b = m.bounds
  return (u - (b[1] + b[3]) / 2) * k + S.ox, -(v - (b[2] + b[4]) / 2) * k + S.oy
end

function D.Layout()
  local e = list()[S.sel]
  local m = e and e.map
  if not (m and U.vp) then return end
  local k = baseK(m) * S.zoom
  local w, h = vpSize()
  for _, it in ipairs(U.items) do
    local x = it[1]
    if it[6] and it[6] % 2 == 1 then x:SetSize(it[5] * k + 0.5, it[4] * k + 0.5) else x:SetSize(it[4] * k + 0.5, it[5] * k + 0.5) end
    local sx, sy = toScreen(m, it[2], it[3], k)
    x:ClearAllPoints()
    x:SetPoint("CENTER", U.vp, "TOPLEFT", w / 2 + sx, -h / 2 + sy)
  end
  for _, p in ipairs(U.pins) do
    if p:IsShown() and p.u then
      local sx, sy = toScreen(m, p.u, p.v, k)
      p:ClearAllPoints()
      p:SetPoint("CENTER", U.vp, "TOPLEFT", w / 2 + sx, -h / 2 + sy)
    end
  end
end

local nTex = 0
local function nextTexture(image, layer, sub)
  nTex = nTex + 1
  local x = U.tex[nTex]
  if not x then x = U.canvas:CreateTexture(nil, layer); U.tex[nTex] = x end
  if x._masked and U.mask and x.RemoveMaskTexture then pcall(x.RemoveMaskTexture, x, U.mask); x._masked = nil end
  x:SetTexture(type(image) == "string" and (ASSET .. image) or image)
  pcall(x.SetDrawLayer, x, layer, sub or 0)
  pcall(x.SetVertexColor, x, 1, 1, 1, 1)
  pcall(x.SetRotation, x, 0)
  pcall(x.SetTexCoord, x, 0, 1, 0, 1)
  x:Show()
  return x
end
local function useMask(x)
  if U.mask and x.AddMaskTexture then pcall(x.AddMaskTexture, x, U.mask); x._masked = true end
end

local function pin(i)
  local p = U.pins[i]
  if p then return p end
  p = CreateFrame("Button", nil, U.pinLayer)
  p:SetSize(28, 28)
  p.disc = p:CreateTexture(nil, "BACKGROUND")
  p.disc:SetAllPoints()
  p.disc:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMask")
  p.icon = p:CreateTexture(nil, "ARTWORK")
  p.icon:SetAllPoints()
  p.num = p:CreateFontString(nil, "OVERLAY", "FHFontNormal")
  p.num:SetPoint("CENTER", 0, 0)
  p.label = p:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
  p.label:SetPoint("TOP", p, "BOTTOM", 0, -2)
  pcall(p.label.SetShadowOffset, p.label, 1, -1)
  local hl = p:CreateTexture(nil, "HIGHLIGHT")
  hl:SetAllPoints()
  hl:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMask")
  pcall(hl.SetBlendMode, hl, "ADD")
  pcall(hl.SetVertexColor, hl, 1, 0.85, 0.4, 0.5)
  p:SetScript("OnEnter", function(self)
    if not (GameTooltip and self.title) then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:AddLine(self.title, 1, 0.82, 0)
    if self.tip then GameTooltip:AddLine(self.tip, 1, 1, 1, true) end
    GameTooltip:Show()
  end)
  p:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
  U.pins[i] = p
  return p
end

-- pořadí bosse podle jména (mapa má vlastní seznam jmen)
local function bossIndex(e, name)
  for i, b in ipairs(e.bosses) do if b.name == name then return i end end
end

function D.DrawMap(e)
  for _, x in ipairs(U.tex) do x:Hide() end
  for _, p in ipairs(U.pins) do p:Hide(); p.u = nil end
  for _, b in ipairs(U.bossBtns) do b:Hide() end
  nTex, U.items = 0, {}
  local m = e.map
  if not m then
    -- bez mapy: bossové jako tlačítka
    U.note:SetText(tx("Mapa pro tento dungeon zatím není – bossové:"))
    for i, b in ipairs(e.bosses) do
      local x = U.bossBtns[i]
      if not x then
        x = FHHub.Button(U.vp, "", 280, 30, nil, "FHFontNormal")
        x:SetPoint("TOPLEFT", 20 + math.floor((i - 1) / 16) * 290, -40 - ((i - 1) % 16) * 33)
        U.bossBtns[i] = x
      end
      local idx = i
      x:SetText(tx(i .. ". " .. b.name .. (b.rare and " (rare)" or "")))
      x:SetScript("OnClick", function() D.SelectBoss(idx) end)
      x:Show()
    end
    return
  end
  local data = (FHDungeonData.maps or {})[m.map] or {}
  local part = m.part
  local function inPart(u, v) return not part or (u >= part[1] and u <= part[3] and v >= part[2] and v <= part[4]) end
  U.mask = nil
  if data.mask and U.canvas.CreateMaskTexture then
    U.maskTex = U.maskTex or U.canvas:CreateMaskTexture()
    U.mask = U.maskTex
    if U.mask then
      pcall(U.mask.SetTexture, U.mask, ASSET .. m.map .. "_mask", "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
      local r = data.mask
      U.items[#U.items + 1] = { U.mask, (r[1] + r[3]) / 2, (r[2] + r[4]) / 2, r[3] - r[1], r[4] - r[2] }
    end
  end
  local shade = (#(data.tiles or {}) > 0 and not data.ground) and 0.6 or 1
  if U.mask then
    for cell, fid in pairs(data.terrain or {}) do
      local row, col = math.floor(cell / 64), cell % 64
      local x = nextTexture(fid, "BACKGROUND", 0)
      pcall(x.SetVertexColor, x, shade, shade, shade, 1)
      useMask(x)
      U.items[#U.items + 1] = { x, (col + 0.5) * TILE, (row + 0.5) * TILE, TILE, TILE }
    end
    for _, a in ipairs(data.art or {}) do
      local x = nextTexture(a[1], "BACKGROUND", 1)
      useMask(x)
      U.items[#U.items + 1] = { x, (a[2] + a[4]) / 2, (a[3] + a[5]) / 2, a[4] - a[2], a[5] - a[3] }
    end
  end
  for _, t in ipairs(data.tiles or {}) do
    if inPart(t[2], t[3]) then
      local x = nextTexture(t[1], "ARTWORK", t[7] or 0)
      local turn = quarterTurn(t[6])
      if turn then
        local c = TURNS[turn]
        pcall(x.SetTexCoord, x, c[1], c[2], c[3], c[4], c[5], c[6], c[7], c[8])
      else
        pcall(x.SetRotation, x, t[6] or 0)
      end
      U.items[#U.items + 1] = { x, t[2], t[3], t[4], t[5], turn or 0 }
    end
  end
  local n = 0
  for i, b in ipairs(m.bosses or {}) do
    n = n + 1
    local p = pin(n)
    local idx = bossIndex(e, b[1]) or i
    p.u, p.v, p.title, p.idx = b[2], b[3], b[1], idx
    p.tip = tx("Klik: loot tohoto bosse")
    p.num:SetText(tostring(idx))
    p.num:Show()
    p.icon:Hide()
    p.disc:Show()
    p.label:SetText(b[1])
    p:SetSize(28, 28)
    p:SetScript("OnClick", function() D.SelectBoss(idx) end)
    p:Show()
  end
  if m.entrance then
    n = n + 1
    local p = pin(n)
    p.u, p.v, p.title, p.tip, p.idx = m.entrance[1], m.entrance[2], tx("Vchod"), nil, nil
    p.num:Hide()
    p.disc:Hide()
    p.label:SetText("")
    p.icon:Show()
    if not (p.icon.SetAtlas and pcall(p.icon.SetAtlas, p.icon, "dungeon")) then
      p.icon:SetTexture("Interface\\Buttons\\UI-SpellbookIcon-NextPage-Up")
    end
    p:SetSize(36, 36)
    p:SetScript("OnClick", nil)
    p:Show()
  end
  U.note:SetText(#(m.bosses or {}) == 0 and tx("Pozice bossů v téhle mapě nejsou známé.") or "")
end

-- zvýraznit vybraného bosse na mapě
local function paintPins()
  for _, p in ipairs(U.pins) do
    if p.idx then
      local on = p.idx == S.boss
      pcall(p.disc.SetVertexColor, p.disc, on and 0.85 or 0.08, on and 0.62 or 0.07, on and 0.15 or 0.05, 0.95)
      pcall(p.num.SetTextColor, p.num, on and 0 or 1, on and 0 or 0.82, on and 0 or 0)
    end
  end
end

-- ===== překreslení =====
function D.Refresh(mapToo)
  if not U.pane then return end
  local L = myLevel()
  U.filter:SetText(tx(DB and DB.mine and "Jen pro můj level (" .. L .. ")" or "Všechny dungeony"))
  local vis = D.Visible()
  S.off = math.max(0, math.min(S.off, math.max(0, #vis - ROWS)))
  for r = 1, ROWS do
    local b = U.rows[r]
    local i = vis[S.off + r]
    local e = i and list()[i]
    b.idx = i
    if e then
      b.text:SetText(tx(string.format("%s%d-%d|r  %s%s", D.LevelColor(e), e.lo, e.hi, e.name, e.map and "" or " |cff888888(bez mapy)|r")))
      pcall(b.bg.SetColorTexture, b.bg, 1, 0.8, 0.3, i == S.sel and 0.25 or 0.04)
      b:Show()
    else
      b:Hide()
    end
  end
  U.up:SetShown(S.off > 0)
  U.down:SetShown(S.off + ROWS < #vis)
  local e = list()[S.sel]
  if not e then
    U.name:SetText(tx("Vyber dungeon vlevo"))
    U.info:SetText("")
    U.boss:SetText("")
    U.desc:SetText("")
    for _, b in ipairs(U.loot) do b:Hide() end
    U.lootUp:Hide(); U.lootDown:Hide()
    return
  end
  if mapToo then D.DrawMap(e); D.Layout() end
  paintPins()
  U.name:SetText(tx(e.name))
  U.info:SetText(tx(string.format("%slevel %d-%d|r  ·  %s", D.LevelColor(e), e.lo, e.hi, e.loc or "")))
  local loot, bname, b = D.Loot(e)
  local nb = #e.bosses + (e.trash and 1 or 0)
  U.boss:SetText(tx(string.format("%d/%d  %s%s", S.boss, nb, bname, b and b.rare and " |cffa0a0ff(rare)|r" or "")))
  U.desc:SetText(tx(b and b.desc or ""))
  S.lootOff = math.max(0, math.min(S.lootOff, math.max(0, #loot - LOOT_ROWS)))
  for r = 1, LOOT_ROWS do
    local row = U.loot[r]
    local it = loot[S.lootOff + r]
    if it then
      local id, name, slot, q, ch = it[1], it[2], it[3], it[4], it[5]
      row.id, row.label = id, name
      row.icon:SetTexture((C_Item and pc(C_Item.GetItemIconByID, id)) or 134400)
      local col = ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
      row.name:SetText(tx(((col and col.hex) or "|cffffffff") .. name .. "|r"))
      local parts = { slot ~= "" and slot or nil }
      if ch then parts[#parts + 1] = ch .. " %" end
      local tag = D.GearTag(id)
      if tag then parts[#parts + 1] = tag end
      row.sub:SetText(tx(table.concat(parts, "  ·  ")))
      row:Show()
    else
      row.id = nil
      row:Hide()
    end
  end
  U.lootUp:SetShown(S.lootOff > 0)
  U.lootDown:SetShown(S.lootOff + LOOT_ROWS < #loot)
end

function D.Show(pane, which)
  local cur = which or D.Current()
  if cur and cur ~= S.sel then
    D.Select(cur)
  elseif not S.sel then
    -- první dungeon, který mi ještě něco dá
    local L = myLevel()
    for i, e in ipairs(list()) do if e.hi >= L then S.sel = i; break end end
    S.sel = S.sel or 1
    D.Select(S.sel)
  else
    D.Refresh(true)
  end
  -- seznam posunout, ať je vybraný vidět
  local vis = D.Visible()
  for pos, i in ipairs(vis) do
    if i == S.sel and (pos <= S.off or pos > S.off + ROWS) then S.off = math.max(0, pos - 3) end
  end
  D.Refresh(false)
end

FHHub.AddTab{ key = "dungeon", label = "Dungeony", order = 40,
  build = function(pane) D.Build(pane) end,
  show = function(pane, _, which) D.Show(pane, which) end }
-- tlačítko na mapě světa otevře Dungeony (v dungeonu ten, ve kterém jsi)
FHHub.MapTab = function() return "dungeon" end

-- předměty se do cache hry načítají postupně -> po načtení překreslit štítky (nejvýš 1× za 0.5 s)
local ev = CreateFrame("Frame")
pcall(ev.RegisterEvent, ev, "ADDON_LOADED")
pcall(ev.RegisterEvent, ev, "GET_ITEM_INFO_RECEIVED")
local pending
ev:SetScript("OnEvent", function(_, event, a1)
  if event == "ADDON_LOADED" then
    if a1 ~= "ForeverHelper" then return end
    FHDungeonDB = FHDungeonDB or {}
    DB = FHDungeonDB
    D.DB = DB
  elseif event == "GET_ITEM_INFO_RECEIVED" then
    if pending or not (U.pane and U.pane:IsShown()) then return end
    pending = true
    local function go() pending = nil; pc(D.Refresh, false) end
    if C_Timer and C_Timer.After then C_Timer.After(0.5, go) else go() end
  end
end)

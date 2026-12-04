-- ForeverHelper – hlavní okno (4.12.2026): jedna záložka pro každý modul (Aukce, Questy, Profese, Dungeony, Cesty,
-- Buffy, Pošta) + Obecné. U modulu: co dělá, jak se otevře, jeho nastavení (řádek = název, tlačítko s hodnotou, popis).
-- Otevření: PRAVÝ klik na tlačítko ForeverHelper u minimapy, tlačítko na mapě světa, /fh, klávesa.
-- LEVÝ klik na tlačítko u minimapy: lišta s posbíranými tlačítky ostatních addonů (jako OneForAll „Collect minimap
-- buttons“, MinimapCollector.lua – GPL; tlačítka hry nechává být, vypnutím se vrátí na místo).
-- Moduly se přihlásí přes FHHub.AddTab{ key, label, order, build(pane), show(pane) } nebo FHHub.AddModule{ …, intro,
-- open = { label, fn }, rows = { { label, value(), desc(), click() } } }.

local tx, pc = FH.tx, FH.pc
local H = { tabs = {} }
FHHub = H

H.W, H.H = 1280, 760
H.TAB_W = 148
local DB

local function btn(parent, label, w, h, onClick, font)
  local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  b:SetSize(w, h)
  -- písmo přes Normal/Highlight/Disabled (4.12.: přes GetFontString ho šablona tlačítka vracela na písmo hry,
  -- takže velikost písma na tlačítkách hlavního okna nefungovala)
  font = font or "FHFontNormal"
  local hi = font:find("Large", 1, true) and "FHFontHighlightLarge" or "FHFontHighlight"
  pcall(b.SetNormalFontObject, b, font)
  pcall(b.SetHighlightFontObject, b, hi)
  pcall(b.SetDisabledFontObject, b, "FHFontDisable")
  b:SetText(tx(label))
  b:SetScript("OnClick", onClick)
  return b
end
H.Button = btn

function H.AddTab(t)
  t.order = t.order or (#H.tabs + 1) * 10
  table.insert(H.tabs, t)
  table.sort(H.tabs, function(a, b) return a.order < b.order end)
end

-- ===== záložka modulu: úvod + tlačítko Otevřít + řádky nastavení =====
local function val(v) if type(v) == "function" then local ok, r = pcall(v); return ok and r or "?" end return v end

function H.AddModule(m)
  H.AddTab{ key = m.key, label = m.label, order = m.order, module = m,
    build = function(pane, t)
      local intro = pane:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
      intro:SetPoint("TOPLEFT", 24, -14)
      intro:SetWidth(H.W - 48)
      pcall(intro.SetJustifyH, intro, "LEFT")
      pcall(intro.SetWordWrap, intro, true)
      t.intro = intro
      local y = -84
      if m.open then
        local o = btn(pane, m.open.label, 300, 40, function()
          if m.open.close ~= false then H.Show(false) end
          pc(m.open.fn)
        end, "FHFontNormalLarge")
        o:SetPoint("TOPLEFT", 24, y)
        t.openBtn = o
        y = y - 56
      end
      -- karty (FH.CardList, stejné jako v aukci / okně profesí): m.cards = { h = výška, sections = fn(repaint) }
      if m.cards and FH.CardList then
        t.cards = FH.CardList(pane, H.W - 40, m.cards.h, { wheel = true })
        t.cards.box:SetPoint("TOPLEFT", 20, y)
        y = y - m.cards.h - 14
      end
      t.rows = {}
      t.rowTop = y
      for i, def in ipairs(m.rows or {}) do
        local ry = y - (i - 1) * 50
        local row = { def = def }
        row.bg = pane:CreateTexture(nil, "BACKGROUND")
        row.bg:SetPoint("TOPLEFT", 10, ry + 4)
        row.bg:SetSize(H.W - 20, 46)
        pcall(row.bg.SetColorTexture, row.bg, 1, 1, 1, i % 2 == 0 and 0.04 or 0)
        row.label = pane:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
        row.label:SetPoint("TOPLEFT", 24, ry - 10)
        row.label:SetText(tx(def.label))
        row.btn = btn(pane, "", 240, 40, nil, "FHFontNormal")
        row.btn:SetPoint("TOPLEFT", 300, ry)
        row.btn:SetScript("OnClick", function()
          pc(def.click)
          H.Paint(t)
        end)
        row.desc = pane:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
        row.desc:SetPoint("TOPLEFT", 560, ry - 2)
        row.desc:SetWidth(H.W - 580)
        pcall(row.desc.SetJustifyH, row.desc, "LEFT")
        pcall(row.desc.SetWordWrap, row.desc, true)
        pcall(row.desc.SetTextColor, row.desc, 0.78, 0.78, 0.78)
        t.rows[i] = row
      end
    end,
    show = function(pane, t) H.Paint(t) end }
end

function H.Paint(t)
  local m = t and t.module
  if not m then return end
  if t.intro then t.intro:SetText(tx(val(m.intro) or "")) end
  if t.openBtn and m.open.enabled then t.openBtn:SetEnabled(val(m.open.enabled) and true or false) end
  if t.cards then
    local ok, secs = pcall(m.cards.sections, function() H.Paint(t) end)
    t.cards:Render(ok and secs or {})
  end
  for _, row in ipairs(t.rows or {}) do
    row.btn:SetText(tx(tostring(val(row.def.value) or "")))
    row.desc:SetText(tx(tostring(val(row.def.desc) or "")))
  end
  H.LayoutRows(t)
end

-- řádky pod sebe podle výšky popisu (4.12.: při větším písmu se 3řádkový popis kreslil přes další řádek)
function H.LayoutRows(t)
  local y = t.rowTop
  if not y then return end
  for i, row in ipairs(t.rows or {}) do
    local dh = row.desc.GetStringHeight and row.desc:GetStringHeight()
    local h = math.max(46, (type(dh) == "number" and dh or 0) + 10)
    row.bg:ClearAllPoints(); row.bg:SetPoint("TOPLEFT", 10, y + 4); row.bg:SetSize(H.W - 20, h)
    row.label:ClearAllPoints(); row.label:SetPoint("TOPLEFT", 24, y - 10)
    row.btn:ClearAllPoints(); row.btn:SetPoint("TOPLEFT", 300, y)
    row.desc:ClearAllPoints(); row.desc:SetPoint("TOPLEFT", 560, y - 2)
    y = y - h - 4
  end
end

function H.Tab(key) for _, t in ipairs(H.tabs) do if t.key == key then return t end end end

-- ===== okno =====
function H.Build()
  if H.frame then return H.frame end
  local ok, f = pcall(CreateFrame, "Frame", "ForeverHelperHub", UIParent, "BasicFrameTemplateWithInset")
  if not ok or not f then
    f = CreateFrame("Frame", "ForeverHelperHub", UIParent)
    local bg = f:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.05, 0.07, 0.96)
  end
  H.frame = f
  f:SetSize(H.W, H.H)
  f:SetFrameStrata("HIGH")
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  f:Hide()
  if f.HookScript then f:HookScript("OnHide", function() if not f:IsShown() then FH.CursorFocus(f, false) end end) end
  if UISpecialFrames then table.insert(UISpecialFrames, "ForeverHelperHub") end
  local title = f:CreateFontString(nil, "OVERLAY", "FHFontNormal")
  title:SetPoint("TOPLEFT", 38, -6)
  title:SetText("ForeverHelper")
  FH.ShotButton(f, 10, -2)
  local x = 10
  for _, t in ipairs(H.tabs) do
    local w = t.width or H.TAB_W
    local b = btn(f, t.label, w, 40, function() H.Open(t.key) end)
    b:SetPoint("TOPLEFT", x, -30)
    x = x + w + 6
    t.button = b
    local pane = CreateFrame("Frame", nil, f)
    pane:SetPoint("TOPLEFT", 0, -76)
    pane:SetPoint("BOTTOMRIGHT", 0, 0)
    pane:Hide()
    t.pane = pane
  end
  return f
end

function H.Current() return H.Tab(DB and DB.tab) or H.tabs[1] end

function H.Open(key, ...)
  H.Build()
  if key and DB and H.Tab(key) then DB.tab = key end
  local cur = H.Current()
  for _, t in ipairs(H.tabs) do
    local on = t == cur
    if on and not t.built then t.built = true; if t.build then t.build(t.pane, t) end end
    if t.pane then t.pane:SetShown(on) end
    if t.button and t.button.LockHighlight then
      if on then pcall(t.button.LockHighlight, t.button) else pcall(t.button.UnlockHighlight, t.button) end
    end
  end
  if not H.frame:IsShown() then H.Show(true) end
  if cur and cur.show then cur.show(cur.pane, cur, ...) end
end

function H.Show(on)
  H.Build()
  if not on then H.frame:Hide() return end
  if not FH.FitScale(H.frame, H.W, H.H) then
    H.frame:ClearAllPoints()
    H.frame:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
  end
  H.frame:Show()
  FH.CursorFocus(H.frame, true)
end

function FHHub_Toggle()
  H.Build()
  if H.frame:IsShown() then H.Show(false) else H.Open() end
end

-- ===== tlačítko na mapě světa (vpravo nahoře v mapě) =====
function H.MapButton()
  local W = _G.WorldMapFrame
  if H.mapBtn or not W then return end
  local anchor = W.ScrollContainer or W
  local b = btn(W, "ForeverHelper", 150, 30, function()
    -- mapu zavřít (mimo boj – v boji se okna hry přepínat nesmí) a otevřít naše okno
    if not (InCombatLockdown and InCombatLockdown()) then
      if HideUIPanel then pc(HideUIPanel, W) else W:Hide() end
    end
    H.Open(H.MapTab and H.MapTab() or nil)
  end, "FHFontNormal")
  b:SetPoint("TOPRIGHT", anchor, "TOPRIGHT", -8, -8)
  pcall(b.SetFrameStrata, b, "HIGH")
  pcall(b.SetFrameLevel, b, math.min(((anchor.GetFrameLevel and anchor:GetFrameLevel()) or 1) + 2200, 9000))
  b:SetScript("OnEnter", function(self)
    if not GameTooltip then return end
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:AddLine("ForeverHelper", 1, 0.82, 0.2)
    GameTooltip:AddLine(tx("Dungeony (mapa, bossové, loot) a nastavení modulů"), 1, 1, 1)
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
  H.mapBtn = b
  if DB and DB.noMapBtn then b:Hide() end
end

-- ===== sběrač tlačítek ostatních addonů (lišta u našeho tlačítka) =====
local C = { collected = {}, hooked = {} }
H.C = C
local PER_ROW, SLOT, PAD = 8, 34, 6
local probe = CreateFrame("Frame")
local realSetPoint, realClearAllPoints = probe.SetPoint, probe.ClearAllPoints
local realSetParent, realSetStrata, realSetLevel = probe.SetParent, probe.SetFrameStrata, probe.SetFrameLevel
local function noop() end
-- části minimapy hry a špendlíky se nesbírají
local SKIP_PREFIX = { "MiniMap", "Minimap", "GameTimeFrame", "TimeManager", "QueueStatus", "GarrisonLandingPage",
  "ExpansionLandingPage", "LFGMinimap", "BattlefieldMinimap", "AddonCompartment", "HelpOpenWeb", "FeedbackUIButton",
  "ForeverHelper" }
local SKIP_WORD = { "Pin", "HandyNotes", "GatherMate", "TomTom", "^TTMinimapButton", "Arrow", "Ping", "Blip", "Node", "Icon%d+$" }

local function collecting() return not (DB and DB.noCollect) end

function C.IsCandidate(f)
  if type(f) ~= "table" or C.collected[f] or f == H.mmBtn or f == C.bar then return false end
  if f.IsForbidden and f:IsForbidden() then return false end
  local name = f.GetName and f:GetName()
  if type(name) ~= "string" or name == "" then return false end
  if name:find("^LibDBIcon10_") then return true end
  if name:find("^MinimapButton_") and name:find("LibDBIcon", 1, true) then return true end
  for _, p in ipairs(SKIP_PREFIX) do if name:sub(1, #p) == p then return false end end
  for _, w in ipairs(SKIP_WORD) do if name:find(w) then return false end end
  local clickable = (f.IsObjectType and f:IsObjectType("Button"))
    or (f.HasScript and f:HasScript("OnMouseUp") and f:GetScript("OnMouseUp"))
  if not clickable then return false end
  local w, h = f:GetWidth(), f:GetHeight()
  if type(w) ~= "number" or type(h) ~= "number" then return false end
  return w >= 18 and w <= 48 and h >= 18 and h <= 48 and math.abs(w - h) <= 10
end

function C.Sorted()
  local list = {}
  for f in pairs(C.collected) do list[#list + 1] = f end
  table.sort(list, function(a, b) return (a:GetName() or "") < (b:GetName() or "") end)
  return list
end

function C.Collect(f)
  local s = { parent = f:GetParent(), scale = f:GetScale(), strata = f:GetFrameStrata(), level = f:GetFrameLevel(), points = {} }
  if f.IsFrameStrataFixed and f.SetFixedFrameStrata then s.fixedStrata = f:IsFrameStrataFixed(); pcall(f.SetFixedFrameStrata, f, false) end
  if f.IsFrameLevelFixed and f.SetFixedFrameLevel then s.fixedLevel = f:IsFrameLevelFixed(); pcall(f.SetFixedFrameLevel, f, false) end
  for i = 1, (f.GetNumPoints and f:GetNumPoints() or 0) do s.points[i] = { f:GetPoint(i) } end
  C.collected[f] = s
  -- jejich addon by si je jinak přitáhl zpátky k minimapě
  f.SetPoint, f.ClearAllPoints, f.SetParent, f.SetFrameStrata, f.SetFrameLevel = noop, noop, noop, noop, noop
  realSetParent(f, C.bar)
  realSetStrata(f, "MEDIUM")
  realSetLevel(f, math.max((C.bar:GetFrameLevel() or 1) + 5, f:GetFrameLevel() or 0))
  if f.SetAlpha then f:SetAlpha(1) end
  local w, h = f:GetWidth(), f:GetHeight()
  local size = math.max(type(w) == "number" and w or 31, type(h) == "number" and h or 31)
  f:SetScale(size > 0 and math.min(1, 31 / size) or 1)
  if not C.hooked[f] and f.HookScript then
    C.hooked[f] = true
    f:HookScript("OnShow", function() if C.collected[f] then C.Layout() end end)
    f:HookScript("OnHide", function() if C.collected[f] then C.Layout() end end)
  end
end

function C.Release(f)
  local s = C.collected[f]
  if not s then return end
  C.collected[f] = nil
  f.SetPoint, f.ClearAllPoints, f.SetParent, f.SetFrameStrata, f.SetFrameLevel = nil, nil, nil, nil, nil
  f:SetParent(s.parent or Minimap)
  f:SetScale(s.scale or 1)
  if s.strata then f:SetFrameStrata(s.strata) end
  if s.level then f:SetFrameLevel(s.level) end
  if s.fixedStrata then pcall(f.SetFixedFrameStrata, f, true) end
  if s.fixedLevel then pcall(f.SetFixedFrameLevel, f, true) end
  f:ClearAllPoints()
  for _, p in ipairs(s.points) do pcall(f.SetPoint, f, unpack(p)) end
end

function C.Build()
  if C.bar then return end
  local bar = CreateFrame("Frame", "ForeverHelperCollectorBar", UIParent)
  pcall(bar.SetFrameStrata, bar, "MEDIUM")
  pcall(bar.SetFrameLevel, bar, 2)
  pcall(bar.SetClampedToScreen, bar, true)
  pcall(bar.EnableMouse, bar, true)
  local bg = bar:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  pcall(bg.SetColorTexture, bg, 0.06, 0.05, 0.04, 0.95)
  bar.empty = bar:CreateFontString(nil, "OVERLAY", "FHFontDisableSmall")
  bar.empty:SetPoint("CENTER")
  bar.empty:SetText(tx("Žádná tlačítka jiných addonů u minimapy"))
  bar:Hide()
  C.bar = bar
end

function C.Scan()
  if not (collecting() and C.bar) then return end
  local found = false
  for _, parent in ipairs({ _G.Minimap, _G.MinimapBackdrop, _G.MinimapCluster }) do
    if type(parent) == "table" and parent.GetChildren then
      for _, f in ipairs({ parent:GetChildren() }) do
        if C.IsCandidate(f) then C.Collect(f); found = true end
      end
    end
  end
  if found then C.Layout() end
end

function C.Layout()
  local bar, own = C.bar, H.mmBtn
  if not (bar and own) then return end
  local list = {}
  for _, f in ipairs(C.Sorted()) do if f:IsShown() then list[#list + 1] = f end end
  local n = #list
  local cols, rows = math.max(1, math.min(PER_ROW, n)), math.max(1, math.ceil(n / PER_ROW))
  bar:SetSize(cols * SLOT + PAD * 2, rows * SLOT + PAD * 2)
  bar.empty:SetShown(n == 0)
  if n == 0 then bar:SetSize(300, 40) end
  -- otevřít směrem do středu obrazovky
  local cx = own.GetCenter and own:GetCenter()
  local sw = UIParent.GetWidth and UIParent:GetWidth()
  local left = type(cx) == "number" and type(sw) == "number" and cx > sw / 2
  realClearAllPoints(bar)
  if left then realSetPoint(bar, "TOPRIGHT", own, "TOPLEFT", -4, 0) else realSetPoint(bar, "TOPLEFT", own, "TOPRIGHT", 4, 0) end
  for i, f in ipairs(list) do
    local col, row = (i - 1) % PER_ROW, math.floor((i - 1) / PER_ROW)
    local sc = f:GetScale() or 1
    realClearAllPoints(f)
    realSetPoint(f, "CENTER", bar, "TOPLEFT", (PAD + col * SLOT + SLOT / 2) / sc, -(PAD + row * SLOT + SLOT / 2) / sc)
  end
end

function C.Toggle()
  C.Build()
  if C.bar:IsShown() then C.bar:Hide() return end
  C.Scan()
  C.Layout()
  C.bar:Show()
end

-- zapnout / vypnout sbírání (vypnutí vrátí tlačítka k minimapě)
function C.Refresh()
  if collecting() then
    C.Build()
    C.Scan()
  else
    if C.bar then C.bar:Hide() end
    for _, f in ipairs(C.Sorted()) do C.Release(f) end
  end
end

-- ===== tlačítko u minimapy: levý klik = lišta tlačítek addonů, pravý = hlavní okno, tažení = posun =====
H.MM_ICON = "Interface\\Icons\\INV_Misc_Book_09"
-- 4.12.: velké tlačítko vedle minimapy (ne na jejím okraji) – výchozí místo jako měl OneForAll
-- (TOPRIGHT obrazovky -232, o kus níž), tažením kamkoli, místo se pamatuje (DB.mmPos), velikost DB.mmSize
-- 4.12. večer: 80 bylo „hrozně obrovské“ -> výchozí poloviční 40
H.MM_SIZES = { 32, 40, 48, 64 }
H.MM_DEFAULT = 40
function H.MmSize()
  local s = DB and DB.mmSize
  for _, v in ipairs(H.MM_SIZES) do if v == s then return s end end
  return H.MM_DEFAULT   -- nic / stará velikost z dřívější řady
end
function H.MinimapPlace()
  local b = H.mmBtn
  if not b then return end
  local s = H.MmSize()
  b:SetSize(s, s)
  if b.icon then b.icon:SetSize(s * 0.62, s * 0.62) end
  if b.ring then b.ring:SetSize(s * 1.69, s * 1.69) end
  b:ClearAllPoints()
  local p = DB and DB.mmPos
  if p and p[1] then
    b:SetPoint(p[1], UIParent, p[1], p[2] or 0, p[3] or 0)
  else
    b:SetPoint("TOPRIGHT", UIParent, "TOPRIGHT", -232, -60)
  end
end

function H.MinimapClick(button)
  if button == "RightButton" or not collecting() then
    if C.bar then C.bar:Hide() end
    FHHub_Toggle()
  else
    C.Toggle()
  end
end

function H.MinimapButton()
  if H.mmBtn then return end
  -- 4.12.: na UIParent vedle minimapy (dřív malé na okraji minimapy)
  local b = CreateFrame("Button", "ForeverHelperMinimapButton", UIParent)
  pcall(b.SetFrameStrata, b, "MEDIUM")
  pcall(b.SetFrameLevel, b, 20)
  pcall(b.SetMovable, b, true)
  pcall(b.SetClampedToScreen, b, true)
  local icon = b:CreateTexture(nil, "BACKGROUND")
  icon:SetPoint("CENTER", 0, 0)
  icon:SetTexture(H.MM_ICON)
  pcall(icon.SetTexCoord, icon, 0.07, 0.93, 0.07, 0.93)
  b.icon = icon
  local ring = b:CreateTexture(nil, "OVERLAY")
  ring:SetPoint("TOPLEFT", 0, 0)   -- textura rámečku má kroužek v levé horní části (jako u minimapy)
  ring:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
  b.ring = ring
  local hi = b:CreateTexture(nil, "HIGHLIGHT")
  hi:SetAllPoints(icon)
  hi:SetTexture(H.MM_ICON)
  pcall(hi.SetBlendMode, hi, "ADD")
  pcall(hi.SetAlpha, hi, 0.35)
  pcall(b.RegisterForClicks, b, "LeftButtonUp", "RightButtonUp")
  pcall(b.RegisterForDrag, b, "LeftButton")
  b:SetScript("OnClick", function(_, button) H.MinimapClick(button) end)
  b:SetScript("OnDragStart", function(self)
    if C.bar then C.bar:Hide() end
    pcall(self.StartMoving, self)
  end)
  b:SetScript("OnDragStop", function(self)
    pcall(self.StopMovingOrSizing, self)
    -- uložit k pravému hornímu rohu obrazovky (stejně jako výchozí místo)
    local r, t = self.GetRight and self:GetRight(), self.GetTop and self:GetTop()
    local w, h = UIParent:GetWidth(), UIParent:GetHeight()
    if DB and type(r) == "number" and type(t) == "number" and type(w) == "number" and type(h) == "number" then
      DB.mmPos = { "TOPRIGHT", math.floor(r - w + 0.5), math.floor(t - h + 0.5) }
    end
    H.MinimapPlace()
  end)
  b:SetScript("OnEnter", function(self)
    if not GameTooltip then return end
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:AddLine("ForeverHelper", 1, 0.82, 0.2)
    if collecting() then GameTooltip:AddLine(tx("Klik: tlačítka ostatních addonů"), 1, 1, 1) end
    GameTooltip:AddLine(tx((collecting() and "Pravý klik" or "Klik") .. ": okno ForeverHelper (moduly a nastavení)"), 1, 1, 1)
    GameTooltip:AddLine(tx("Tažení: přesunout kamkoli (velikost v Obecné)"), 0.8, 0.8, 0.8)
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
  H.mmBtn = b
  H.MinimapPlace()
  if DB and DB.noMmBtn then b:Hide() end
end

-- ===== záložky modulů =====
local function onOff(v) return v and "|cff40ff40zapnuto|r" or "|cffaaaaaavypnuto|r" end
local function AHDB() return _G.AHAdvisorDB end

H.AddModule{ key = "ah", label = "Aukce", order = 10,
  intro = "Aukce: rady co koupit a prodat, tlačítka KUP / PRODEJ, ceny v tooltipu předmětů. Okno se otevře samo, "
    .. "když otevřeš aukci (u aukcionáře). Nastavení je stejné jako záložka Nastavení v okně aukce.",
  rows = (function()
    local rows = {}
    rows[1] = { label = "Cena v tooltipu",
      value = function() return onOff(not (AHDB() and AHDB().ttPrice == false)) end,
      desc = "Řádek „Aukce: …“ u každého předmětu: poslední viděná cena, obvyklá cena a jak rychle se prodává.",
      click = function() local d = AHDB(); if d then d.ttPrice = (d.ttPrice == false) and true or false end end }
    -- řádky z nastavení aukce (AH/Core.lua); velikost písma je v Obecné
    for _, def in ipairs(_G.AHAdvisor_SET_ROWS or {}) do
      if def.label ~= "Velikost zobrazení" then rows[#rows + 1] = def end
    end
    return rows
  end)() }

H.AddModule{ key = "quest", label = "Questy", order = 20,
  intro = "Questy: panel se seznamem questů (co vzít, kam jít, co odevzdat), šipka k cíli a značka na mapě. "
    .. "Vlastní data questů, Questie není potřeba.",
  open = { label = "Rozbalit / sbalit panel questů", fn = function() if QuestAdvisor_Toggle then QuestAdvisor_Toggle() end end },
  rows = {
    { label = "Automatické questy",
      value = function() return onOff(not (QuestAdvisorDB and QuestAdvisorDB.autoQuest == false)) end,
      desc = "Klik na NPC: quest se sám vezme a odevzdá. Odměnu na výběr jen předvybere (lepší výbava, jinak "
        .. "nejdražší) – potvrdíš sám. Se Shiftem nic automaticky.",
      click = function() if QuestAdvisor_ToggleAuto then QuestAdvisor_ToggleAuto() end end },
    { label = "Questy na mapě",
      value = function() return onOff(not (QuestAdvisorDB and QuestAdvisorDB.mapPins == false)) end,
      desc = "Na mapě i minimapě: ! = quest k vzetí, ? = odevzdat, tečka = místo úkolu (questy v logu). "
        .. "Klik na ikonku = vybrat quest v panelu.",
      click = function() if QuestAdvisor_TogglePins then QuestAdvisor_TogglePins() end end },
    { label = "Značky u mobů",
      value = function() return onOff(not (QuestAdvisorDB and QuestAdvisorDB.questMarks == false)) end,
      desc = "U nameplatu moba: meč = zabít pro quest, batoh = padá z něj questový předmět, s postupem (3/10).",
      click = function() if QuestAdvisor_ToggleMarks then QuestAdvisor_ToggleMarks() end end },
    { label = "Šipka k cíli",
      value = function() return onOff(not (QuestAdvisorDB and QuestAdvisorDB.arrow == false)) end,
      desc = "Velká šipka uprostřed obrazovky ukazuje směr a vzdálenost k cíli vybraného questu.",
      click = function() if QuestAdvisor_ToggleArrow then QuestAdvisor_ToggleArrow() end end },
    { label = "Řazení",
      value = function() return (QuestAdvisorDB and QuestAdvisorDB.sort == "near") and "nejbližší" or "nejlepší" end,
      desc = "Nejlepší = podle zkušeností a úrovně, nejbližší = podle vzdálenosti od tebe.",
      click = function() if QuestAdvisor_CycleSort then QuestAdvisor_CycleSort() end end },
    { label = "Sledování questů hry",
      value = function() return onOff(QuestAdvisorDB and QuestAdvisorDB.blizzTracker) end,
      desc = "Původní seznam questů hry (vpravo) vedle našeho panelu.",
      click = function() if QuestAdvisor_ToggleBlizzTracker then QuestAdvisor_ToggleBlizzTracker() end end },
  } }

H.AddModule{ key = "prof", label = "Profese", order = 30,
  intro = "Klik na profesi rozbalí pohledy, klik na pohled rovnou otevře okno profesí (recepty se ziskem, plán na "
    .. "skill, trenéři na mapě). Suroviny nakoupíš v aukci (záložka Profese).",
  -- 4.12.: místo tlačítka „Otevřít okno profesí“ stejné karty jako v okně profesí a v aukci
  cards = { h = 400, sections = function(repaint)
    if not FHProf_CardSections then return {} end
    return FHProf_CardSections(function(d) H.Show(false); FHProf_OpenAt(d.prof, d.view) end, repaint)
  end },
  rows = {
    { label = "Místo okna hry",
      value = function() return onOff(not (FHProfDB and FHProfDB.replace == false)) end,
      desc = "Při otevření profese se ukáže naše okno místo okna hry (v našem okně je tlačítko Původní okno).",
      click = function() if FHProfDB then FHProfDB.replace = (FHProfDB.replace == false) and true or false end end },
    { label = "Velikost okna",
      value = function() return (FHProfDB and FHProfDB.fit == false) and "menší okno" or "celá obrazovka" end,
      desc = "Celá obrazovka = okno přes celou hru. Menší okno jde posunout tažením.",
      click = function()
        if FHProf_ToggleFit and FHProfDB then FHProf_ToggleFit()
        elseif FHProfDB then FHProfDB.fit = (FHProfDB.fit == false) and true or false end
      end },
  } }

-- Dungeony: vlastní záložka (dungeon/addon/Dungeon, order 40)

H.AddModule{ key = "travel", label = "Cesty", order = 50,
  intro = "Cesty: ikonky lodí, vzducholodí a tramvaje na mapě světa (po najetí kam jedou) a nápis nahoře na "
    .. "obrazovce, když stojíš u přístavu.",
  rows = {
    { label = "Ikonky na mapě",
      value = function() return onOff(not (FHTravelDB and FHTravelDB.noMap)) end,
      desc = "Ikonka u každého přístavu a vstupu do tramvaje; linky jen pro druhou frakci šedě.",
      click = function() if FHTravelDB then FHTravelDB.noMap = (not FHTravelDB.noMap) or nil end end },
    { label = "Nápis u přístavu",
      value = function() return onOff(not (FHTravelDB and FHTravelDB.noBanner)) end,
      desc = "Do ~40 yardů od přístavu: „Loď -> Theramore Isle, Dustwallow Marsh“.",
      click = function()
        if FHTravelDB then FHTravelDB.noBanner = (not FHTravelDB.noBanner) or nil end
        if FHTravel and FHTravel.UpdateBanner then pc(FHTravel.UpdateBanner) end
      end },
  } }

H.AddModule{ key = "buff", label = "Buffy", order = 60,
  intro = "Buffy (místo addonu Manners): okénko s tlačítkem, když ti chybí buff, někdo z party ho nemá, někdo tě "
    .. "buffnul (oplatit) nebo jde něco dispellnout. Klik (nebo klávesa v Key Bindings) = sešle se. V boji se schová.",
  rows = {
    { label = "Okénko Buffy",
      value = function() return onOff(not (FHBuffDB and FHBuffDB.off)) end,
      desc = "Vypnuto = okénko se neukazuje vůbec (totéž co /fhbuff off). Posun: Shift + tažení okénka.",
      click = function()
        if FHBuffDB then FHBuffDB.off = (not FHBuffDB.off) or nil end
        if FHBuff and FHBuff.Update then pc(FHBuff.Update, true) end
      end },
  } }

H.AddModule{ key = "mail", label = "Pošta", order = 70,
  intro = "Pošta: panel vedle poštovní schránky (otevře se sám u schránky). Komu = tvoje další postavy, zlato "
    .. "jedním klikem (10g / 50g / 100g / vše), přiložení materiálu na plán profese druhé postavy, „Vybrat vše“ u "
    .. "došlé pošty. Dopis vždy odesíláš ty tlačítkem Send ve hře.\n\nPošta nemá žádné nastavení.",
  rows = {} }

H.AddModule{ key = "general", label = "Obecné", order = 90,
  intro = "Obecné nastavení ForeverHelperu.",
  rows = {
    { label = "Velikost zobrazení",
      value = function() return FH.DisplayLabel((AHDB() and AHDB().fontSmall) or FH.fontSmall or FH.FONT_SMALL_DEFAULT) end,
      desc = FH.DISPLAY_DESC,
      click = function()
        local nxt = FH.DisplayNext((AHDB() and AHDB().fontSmall) or FH.fontSmall or FH.FONT_SMALL_DEFAULT)
        if AHDB() then AHDB().fontSmall = nxt end
        if FH.SetSmallFont then pc(FH.SetSmallFont, nxt) end
      end },
    { label = "Tlačítka addonů",
      value = function() return onOff(collecting()) end,
      desc = "Tlačítka ostatních addonů od minimapy schovat do lišty: levý klik na tlačítko ForeverHelper ji otevře. "
        .. "Vypnuto = vrátí se k minimapě.",
      click = function() if DB then DB.noCollect = (not DB.noCollect) or nil end; C.Refresh() end },
    { label = "Tlačítko u minimapy",
      value = function() return onOff(not (DB and DB.noMmBtn)) end,
      desc = "Velké tlačítko vlevo od minimapy, tažením jde přesunout. Bez něj se okno otevře tlačítkem na mapě "
        .. "světa, /fh nebo klávesou (Key Bindings > ForeverHelper).",
      click = function()
        if DB then DB.noMmBtn = (not DB.noMmBtn) or nil end
        if H.mmBtn then H.mmBtn:SetShown(not DB.noMmBtn) end
      end },
    { label = "Velikost tlačítka",
      value = function() return tostring(H.MmSize()) end,
      desc = "Velikost tlačítka ForeverHelper u minimapy (32 / 40 / 48 / 64).",
      click = function()
        if not DB then return end
        local cur, nxt = H.MmSize(), H.MM_SIZES[1]
        for i, s in ipairs(H.MM_SIZES) do if s == cur then nxt = H.MM_SIZES[i % #H.MM_SIZES + 1] end end
        DB.mmSize = nxt
        H.MinimapPlace()
      end },
    { label = "Místo tlačítka",
      value = "vrátit",
      desc = "Vrátí tlačítko ForeverHelper na výchozí místo vlevo od minimapy (kdyby se ztratilo po přesunutí).",
      click = function() if DB then DB.mmPos = nil end; H.MinimapPlace() end },
    { label = "Pořídit snímek",
      value = "vyfotit",
      desc = "Zavře tohle okno a za chvilku uloží snímek obrazovky + popis otevřených oken ForeverHelperu (co se "
        .. "nevejde, přetéká, překrývá). Rychleji: ikonka vlevo nahoře v každém okně, /fh foto nebo klávesa "
        .. "(Key Bindings > ForeverHelper > Pořídit snímek).",
      click = function()
        H.Show(false)
        if C_Timer and C_Timer.After then C_Timer.After(0.5, FHHub_Screenshot) else FHHub_Screenshot() end
      end },
    { label = "Tlačítko na mapě",
      value = function() return onOff(not (DB and DB.noMapBtn)) end,
      desc = "Tlačítko ForeverHelper vpravo nahoře v mapě světa (otevře Dungeony).",
      click = function()
        if DB then DB.noMapBtn = (not DB.noMapBtn) or nil end
        if H.mapBtn then H.mapBtn:SetShown(not DB.noMapBtn) end
      end },
  } }

-- ===== snímek pro Clauda (4.12.: uživatel nechce fotit Deck telefonem) =====
-- Screenshot() hry -> _forever_/Screenshots/*.jpg (Claude si ho stáhne přes ssh: suite/debug_pull.py) + popis našich
-- otevřených oken do FHHubDB.debug (do souboru se zapíše po /reload / odhlášení): každý viditelný text s polohou a
-- značkami ZKRÁCENO (nevejde se), VEN (přesahuje okno), PŘEKRYV (kreslí se přes jiný text).
local function rect(o)
  local l, t, w, h = o:GetLeft(), o:GetTop(), o:GetWidth(), o:GetHeight()
  if type(l) ~= "number" or type(t) ~= "number" or type(w) ~= "number" or type(h) ~= "number" then return nil end
  return { l, t - h, l + w, t }   -- vlevo, dole, vpravo, nahoře
end
local function visible(o) return o.IsVisible and o:IsVisible() end
function H.Dump()
  local out = { t = date and date("%Y-%m-%d %H:%M:%S") or "?", font = FH.fontSmall, windows = {} }
  if UIParent and UIParent.GetWidth then
    local function num(v) return type(v) == "number" and v or 0 end
    out.screen = string.format("%dx%d scale %.2f", num(UIParent:GetWidth()), num(UIParent:GetHeight()),
      num(UIParent.GetEffectiveScale and UIParent:GetEffectiveScale()))
  end
  for _, name in ipairs(FH.ROOTS or {}) do
    local root = _G[name]
    if type(root) == "table" and visible(root) then
      local rr = rect(root)
      local texts = {}
      local function walk(f, depth)
        if depth > 12 or #texts >= 400 then return end
        if f.GetRegions then
          for _, r in ipairs({ f:GetRegions() }) do
            if r.IsObjectType and r:IsObjectType("FontString") and visible(r) then
              local s = r.GetText and r:GetText()
              local rc = rect(r)
              if s and s ~= "" and rc then texts[#texts + 1] = { fs = r, s = s, r = rc } end
            end
          end
        end
        if f.GetChildren then
          for _, c in ipairs({ f:GetChildren() }) do if visible(c) then walk(c, depth + 1) end end
        end
      end
      walk(root, 0)
      local lines = { string.format("okno %s: %s", name, rr and string.format("%.0f,%.0f až %.0f,%.0f", rr[1], rr[2], rr[3], rr[4]) or "?") }
      for i, x in ipairs(texts) do
        local flags = {}
        if x.fs.IsTruncated and select(2, pcall(x.fs.IsTruncated, x.fs)) == true then flags[#flags + 1] = "ZKRÁCENO" end
        local sw = x.fs.GetStringWidth and x.fs:GetStringWidth()
        if rr and (x.r[1] < rr[1] - 2 or x.r[3] > rr[3] + 2 or x.r[2] < rr[2] - 2 or x.r[4] > rr[4] + 2) then flags[#flags + 1] = "VEN" end
        for j = 1, i - 1 do
          local y = texts[j].r
          local ox = math.min(x.r[3], y[3]) - math.max(x.r[1], y[1])
          local oy = math.min(x.r[4], y[4]) - math.max(x.r[2], y[2])
          if ox > 4 and oy > 4 then flags[#flags + 1] = "PŘEKRYV s #" .. j; break end
        end
        local s = x.s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("\n", " / ")
        if #s > 90 then s = s:sub(1, 90) .. "…" end
        lines[#lines + 1] = string.format("#%d [%.0f,%.0f %.0fx%.0f%s] %s%s", i, x.r[1], x.r[4], x.r[3] - x.r[1], x.r[4] - x.r[2],
          type(sw) == "number" and string.format(" text %.0f", sw) or "", s, #flags > 0 and ("  <" .. table.concat(flags, ", ") .. ">") or "")
      end
      out.windows[#out.windows + 1] = lines
    end
  end
  -- moduly přidávají vlastní řádky (FH.DUMP_EXTRA: funkce -> seznam řádků), např. Questy: ikonky na mapě
  for _, fn in ipairs(FH.DUMP_EXTRA or {}) do
    local ok, lines = pcall(fn)
    if ok and type(lines) == "table" and #lines > 0 then out.windows[#out.windows + 1] = lines end
  end
  return out
end

function FHHub_Screenshot()
  local d = H.Dump()
  if DB then DB.debug = d end
  local n = 0
  for _, w in ipairs(d.windows) do for _, l in ipairs(w) do if l:find("<", 1, true) then n = n + 1 end end end
  if Screenshot then pc(Screenshot) end
  -- zpráva až po snímku (hra fotí na konci snímku obrazovky -> zpráva hned by na něm byla)
  local function say()
    if DEFAULT_CHAT_FRAME then
      DEFAULT_CHAT_FRAME:AddMessage(tx(string.format("|cff33ff99ForeverHelper|r: snímek uložen (%s, %d oken, %d problémů v textech). "
        .. "Popis oken se uloží po /reload.", d.t, #d.windows, n)))
    end
  end
  if C_Timer and C_Timer.After then C_Timer.After(0.5, say) else say() end
  return d
end

-- po změně velikosti písma překreslit otevřená okna (zalomení textu, výšky řádků)
FH.OnFontChange(function()
  local cur = H.frame and H.frame:IsShown() and H.Current()
  if cur and cur.module then H.Paint(cur) end
  if FHDungeon and FHDungeon.Refresh then pc(FHDungeon.Refresh, false) end
  if AHAdvisor_Refresh then pc(AHAdvisor_Refresh) end
  if FHProf_Refresh and ForeverHelperProf and ForeverHelperProf:IsShown() then pc(FHProf_Refresh) end
end)

-- ===== události =====
local ev = CreateFrame("Frame")
pcall(ev.RegisterEvent, ev, "ADDON_LOADED")
pcall(ev.RegisterEvent, ev, "PLAYER_LOGIN")
local pending = false
ev:SetScript("OnEvent", function(_, event, a1)
  if event == "ADDON_LOADED" then
    if a1 == "Blizzard_WorldMap" and DB then pcall(H.MapButton) end   -- mapa se načetla až teď
    if a1 == "ForeverHelper" then
      FHHubDB = FHHubDB or {}
      DB = FHHubDB
      H.DB = DB
    elseif C.bar and collecting() and not pending and C_Timer and C_Timer.After then
      -- tlačítka dalších addonů přibývají postupně
      pending = true
      C_Timer.After(2, function() pending = false; pc(C.Scan) end)
    end
  elseif event == "PLAYER_LOGIN" then
    pcall(H.MinimapButton)
    pcall(H.MapButton)
    if C_Timer and C_Timer.After then
      C_Timer.After(1, function() pc(C.Refresh) end)
      C_Timer.After(5, function() pc(C.Scan) end)
      C_Timer.After(15, function() pc(C.Scan) end)
    else
      pc(C.Refresh)
    end
  end
end)

SLASH_FHHUB1 = "/fh"
SlashCmdList = SlashCmdList or {}
SlashCmdList.FHHUB = function(msg)
  msg = (msg or ""):lower()
  if msg == "" then FHHub_Toggle()
  elseif msg == "foto" or msg == "snimek" or msg == "snímek" then FHHub_Screenshot()
  else H.Open(msg) end
end
BINDING_NAME_FHHUB_SCREENSHOT = tx("Pořídit snímek (obrazovka + popis oken ForeverHelperu)")
BINDING_HEADER_FHHUB = "ForeverHelper"
BINDING_NAME_FHHUB_TOGGLE = tx("Otevřít / zavřít okno ForeverHelper (moduly, Dungeony, nastavení)")

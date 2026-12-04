-- ForeverHelper – společný kód všech modulů (AH, Quest, Profese), od 3.12.2026. Načítá se první (.toc).
-- Globální tabulka FH: převod textu pro písmo hry, peníze, bezpečné volání, schování herního okna pod naším
-- a kurzor ovladače (ConsolePort na Steam Decku) – sdílené, aby si moduly navzájem nepřekážely
-- (dřív měl AH i Profese každý vlastní háček a při dvou otevřených oknech si kurzor navzájem brali).
-- Ve starých addonech (AHAdvisor / QuestAdvisor, dokud čeká přechod) je soubor v obou – načte se jen jednou.

if FH and FH.common then return end
FH = FH or {}
FH.common = 1

-- ===== písmo (4.12.: malé texty na Decku nečitelné) =====
-- Vlastní písma místo GameFont*Small (10 bodů): FHFontNormalSmall (žluté), FHFontHighlightSmall (bílé),
-- FHFontDisableSmall (šedé). Velikost jde změnit za běhu (AH Nastavení -> Velikost písma, AHAdvisorDB.fontSmall);
-- všechny texty s těmito písmy se přizpůsobí hned.
-- 4.12. (uživatel: „neprojevuje se u všeho“): velikost platí pro VŠECHNA písma našich oken – i FHFontNormal,
-- FHFontNormalLarge… (místo GameFontNormal…): ta mají velikost písma hry + (nastavení − 13), takže při výchozích 13
-- vypadají jako dřív a při 17 jsou o 4 body větší. Malá písma mají přímo nastavenou velikost.
FH.FONT_SMALL_DEFAULT = 13
FH.FONTS = { FHFontNormalSmall = "GameFontNormal", FHFontHighlightSmall = "GameFontHighlight",
             FHFontDisableSmall = "GameFontDisable" }
FH.FONTS_REL = { FHFontNormal = "GameFontNormal", FHFontHighlight = "GameFontHighlight", FHFontDisable = "GameFontDisable",
                 FHFontNormalLarge = "GameFontNormalLarge", FHFontHighlightLarge = "GameFontHighlightLarge",
                 FHFontNormalHuge = "GameFontNormalHuge" }
FH.FONTS_ROW = { FHFontNormalRow = "GameFontNormal", FHFontHighlightRow = "GameFontHighlight" }
FH.ROW_FONT_MAX = 12   -- 4.12.: 13 bylo na hraně tlačítka (bez okraje)
-- dvouřádkový text ve velkých tlačítkách (výška 40: akce dole, „< Zpět / zavřít detail“) – nejvýš 14
FH.FONTS_MID = { FHFontNormalMid = "GameFontNormal", FHFontHighlightMid = "GameFontHighlight" }
FH.MID_FONT_MAX = 14
FH.fontBase = {}   -- [písmo hry] = { soubor, velikost, příznaky } – přečteno jednou, než ho cokoli změní
local function setFont(name, base, sizeFn)
  local f = _G[name]
  local b = _G[base]
  if not f then
    f = CreateFont(name)
    if f and b and f.CopyFontObject then pcall(f.CopyFontObject, f, b) elseif f and b and f.SetFontObject then pcall(f.SetFontObject, f, b) end
  end
  local fb = FH.fontBase[base]
  if not fb and b and b.GetFont then
    local file, sz, flags = b:GetFont()
    if file then fb = { file, tonumber(sz) or 12, flags or "" }; FH.fontBase[base] = fb end
  end
  if f and f.SetFont and fb then pcall(f.SetFont, f, fb[1], sizeFn(fb[2]), fb[3]) end
end
function FH.SetSmallFont(size)
  size = tonumber(size) or FH.FONT_SMALL_DEFAULT
  if not CreateFont then return end
  for name, base in pairs(FH.FONTS) do setFont(name, base, function() return size end) end
  local d = size - FH.FONT_SMALL_DEFAULT
  for name, base in pairs(FH.FONTS_REL) do setFont(name, base, function(s) return math.max(8, s + d) end) end
  -- 4.12.: dvouřádková tlačítka v řádcích tabulek (cena / délka / VYSTAVIT…, Chci) – víc než 13 bodů se do
  -- výšky řádku nevejde (text lezl přes okraj tlačítka) -> nastavená velikost, ale nejvýš FH.ROW_FONT_MAX
  for name, base in pairs(FH.FONTS_ROW) do setFont(name, base, function() return math.min(size, FH.ROW_FONT_MAX) end) end
  for name, base in pairs(FH.FONTS_MID) do setFont(name, base, function() return math.min(size, FH.MID_FONT_MAX) end) end
  FH.fontSmall = size
  -- okna překreslit: hra po změně písma nepřepočítá řádky víceřádkových textů (4.12.: „Zkontroluj aukci“ přes
  -- „Výprodej“) -> texty nastavit znovu; pak moduly překreslí svoje (zalomení, výšky řádků)
  if FH.RelayoutAll then FH.RelayoutAll() end
  for _, fn in ipairs(FH.fontListeners or {}) do pcall(fn, size) end
end
FH.fontListeners = {}

-- 4.12.: „Velikost zobrazení“ (dřív „Velikost písma“ s čísly) – stupně se jmény, společné pro hlavní okno i Aukce.
-- Číslo = velikost malých textů (AHAdvisorDB.fontSmall); ostatní písma se posunou o stejný rozdíl.
FH.DISPLAY_SIZES = { { 12, "malé" }, { 13, "normální" }, { 15, "velké" }, { 17, "větší" }, { 19, "největší" } }
function FH.DisplayLabel(size)
  size = tonumber(size) or FH.FONT_SMALL_DEFAULT
  for _, d in ipairs(FH.DISPLAY_SIZES) do if d[1] == size then return d[2] end end
  return tostring(size)
end
function FH.DisplayNext(size)
  size = tonumber(size) or FH.FONT_SMALL_DEFAULT
  local S = FH.DISPLAY_SIZES
  for i, d in ipairs(S) do if d[1] == size then return S[i % #S + 1][1] end end
  return S[1][1]
end
FH.DISPLAY_DESC = "Velikost textů a tlačítek ve všech oknech ForeverHelperu: malé / normální / velké / větší / největší "
  .. "(na Steam Decku dobře čitelné větší). Projeví se hned."
function FH.OnFontChange(fn) table.insert(FH.fontListeners, fn) end

-- ===== ikonka snímku v každém našem okně (4.12.: uživatel chce „čudlík“ vlevo vedle názvu okna) =====
-- Klik = FHHub_Screenshot (snímek obrazovky + popis oken pro Clauda, hub/addon/Hub). Okno zůstane otevřené.
FH.SHOT_ICON = "Interface\\Icons\\INV_Misc_Spyglass_02"
function FH.ShotButton(parent, x, y)
  if not (parent and CreateFrame) then return nil end
  local b = CreateFrame("Button", nil, parent)
  b:SetSize(22, 22)
  b:SetPoint("TOPLEFT", x or 8, y or -3)
  pcall(b.SetFrameLevel, b, ((parent.GetFrameLevel and parent:GetFrameLevel()) or 1) + 10)
  local t = b:CreateTexture(nil, "ARTWORK")
  t:SetAllPoints()
  t:SetTexture(FH.SHOT_ICON)
  pcall(b.SetHighlightTexture, b, "Interface\\Buttons\\ButtonHilight-Square")
  b:SetScript("OnClick", function(self)
    if GameTooltip then GameTooltip:Hide() end
    if FHHub_Screenshot then pcall(FHHub_Screenshot) end
  end)
  b:SetScript("OnEnter", function(self)
    if not GameTooltip then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:AddLine(FH.tx("Pořídit snímek"), 1, 0.82, 0.2)
    GameTooltip:AddLine(FH.tx("Uloží snímek obrazovky a popis okna"), 1, 1, 1)
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
  parent.fhShot = b
  return b
end

-- ===== texty v našich oknech: přepočítat rozložení, text tlačítek nepouštět přes okraj =====
-- Tlačítka (UIPanelButtonTemplate) mají text bez šířky -> delší text přetekl ven (4.12., Pošta při větším písmu).
-- Text tlačítka dostane šířku tlačítka: zalomí se na 2 řádky, delší se zkrátí na „…“.
FH.ROOTS = { "AHAdvisorFrame", "ForeverHelperProf", "ForeverHelperMail", "ForeverHelperHub", "AHAdvisorVendor",
             "AHAdvisorVendorSell", "AHAdvisorVendorFavor", "FHBuffButton", "FHTravelBanner", "ForeverHelperCollectorBar" }
local function isType(o, t) return o and o.IsObjectType and o:IsObjectType(t) end
function FH.FitButton(b)
  local fs = b.GetFontString and b:GetFontString()
  local w = b.GetWidth and b:GetWidth()
  if not (fs and fs.SetWidth and type(w) == "number" and w > 24) then return end
  fs:SetWidth(w - 12)
  if fs.SetMaxLines then pcall(fs.SetMaxLines, fs, 2) end
end
function FH.Relayout(f, depth)
  depth = depth or 0
  if type(f) ~= "table" or depth > 10 then return end
  if f.GetRegions then
    for _, r in ipairs({ f:GetRegions() }) do
      if isType(r, "FontString") and r.GetText then
        local t = r:GetText()
        if t and t ~= "" then r:SetText(""); r:SetText(t) end
      end
    end
  end
  if isType(f, "Button") then
    FH.FitButton(f)
    local fs = f.GetFontString and f:GetFontString()
    local t = fs and fs:GetText()
    if t and t ~= "" then fs:SetText(""); fs:SetText(t) end
  end
  if f.GetChildren then
    for _, c in ipairs({ f:GetChildren() }) do FH.Relayout(c, depth + 1) end
  end
end
function FH.RelayoutAll()
  for _, n in ipairs(FH.ROOTS) do
    local f = _G[n]
    if type(f) == "table" then pcall(FH.Relayout, f) end
  end
end
-- při prvním otevření každého našeho okna srovnat tlačítka (okna vznikají postupně -> hlídat, dokud nejsou všechna)
do
  local hooked, w, acc = {}, CreateFrame and CreateFrame("Frame"), 0
  if w and w.SetScript then
    w:SetScript("OnUpdate", function(self, el)
      acc = acc + (el or 0)
      if acc < 2 then return end
      acc = 0
      local left = 0
      for _, n in ipairs(FH.ROOTS) do
        local f = _G[n]
        if type(f) == "table" and f.HookScript and not hooked[n] then
          hooked[n] = true
          pcall(f.HookScript, f, "OnShow", function(fr) pcall(FH.Relayout, fr) end)
          if f.IsShown and f:IsShown() then pcall(FH.Relayout, f) end
        elseif not hooked[n] then
          left = left + 1
        end
      end
      if left == 0 then self:SetScript("OnUpdate", nil) end
    end)
  end
end
FH.SetSmallFont()

-- ===== text =====
-- Písmo WoW nemá znaky Latin Extended-A (ě š č ř ž ů ď ť ň …) – ukazují se jako čtverečky.
-- Á é í ó ú ý (Latin-1, i ×) fungují. Šipky a matematické znaky taky ne (2.12.: „→“ = čtvereček).
local TRANSLIT = {
  ["ě"] = "e", ["š"] = "s", ["č"] = "c", ["ř"] = "r", ["ž"] = "z", ["ů"] = "u",
  ["ď"] = "d", ["ť"] = "t", ["ň"] = "n", ["ľ"] = "l", ["ĺ"] = "l", ["ŕ"] = "r",
  ["Ě"] = "E", ["Š"] = "S", ["Č"] = "C", ["Ř"] = "R", ["Ž"] = "Z", ["Ů"] = "U",
  ["Ď"] = "D", ["Ť"] = "T", ["Ň"] = "N",
}
local TRANSLIT3 = { ["→"] = "->", ["−"] = "-", ["≥"] = ">=", ["≤"] = "<=" }
-- přísně (panel questů – jiné písmo): ani „…“, „–“ a „·“
local TRANSLIT3_STRICT = { ["→"] = "->", ["−"] = "-", ["≥"] = ">=", ["≤"] = "<=", ["…"] = "...", ["–"] = "-" }

function FH.tx(s, strict)
  s = tostring(s):gsub("[\196\197][\128-\191]", function(ch) return TRANSLIT[ch] or "?" end)
  local t3 = TRANSLIT3
  if strict then
    s = s:gsub("\194\183", "-")
    t3 = TRANSLIT3_STRICT
  end
  return (s:gsub("\226[\128-\191][\128-\191]", function(ch) return t3[ch] or ch end))
end

-- ===== peníze =====
-- ikonky mincí jako ve hře; nejvýš 2 nejvyšší řády (vejde se do sloupců); nižší řád vždy dvoumístně
-- (2.12.: „1s 4c“ se na Decku četlo jako 1,4s); u zlata s 0 silvery měď, ať „1g 64c“ nevypadá jako přesně 1g
local G = "|TInterface\\MoneyFrame\\UI-GoldIcon:0:0:1:0|t"
local Sv = "|TInterface\\MoneyFrame\\UI-SilverIcon:0:0:1:0|t"
local C = "|TInterface\\MoneyFrame\\UI-CopperIcon:0:0:1:0|t"
function FH.money(c)
  c = math.floor((c or 0) + 0.5)
  local neg = c < 0
  if neg then c = -c end
  local g, s, cu = math.floor(c / 10000), math.floor((c % 10000) / 100), c % 100
  local function two(n) return string.format("%02d", n) end
  local out
  if g > 0 then
    out = g .. G .. (s > 0 and (" " .. two(s) .. Sv) or (cu > 0 and (" " .. two(cu) .. C) or ""))
  elseif s > 0 then
    out = s .. Sv .. (cu > 0 and (" " .. two(cu) .. C) or "")
  else
    out = cu .. C
  end
  return (neg and "-" or "") .. out
end

-- ===== bezpečné volání: chyba / chybějící funkce = nil =====
function FH.pc(f, ...)
  if type(f) ~= "function" then return nil end
  local r = { pcall(f, ...) }
  if not r[1] then return nil end
  return unpack(r, 2)
end

-- ===== běžné zboží od obchodníka? (3.12.) =====
-- Podle počtu obchodníků z dat questů (QAData.vend z QuestieDB, Quest\QData.lua): nitě, barvy, koření… prodává
-- spousta obchodníků; kůže, byliny nebo součástky má jen pár obchodníků s malou náhodnou zásobou (Lhara na
-- Darkmoon Faire, Antonio Perelli) – ty se kupují na aukci. true = běžně u obchodníka, false = ne, nil = nevím
-- (data chybí, třeba starý samostatný addon bez QData.lua).
FH.VENDOR_COMMON = 8
function FH.VendorCommon(id)
  local v = id and _G.QAData and _G.QAData.vend
  if not v then return nil end
  return (v[id] or 0) >= FH.VENDOR_COMMON
end

-- ===== herní okno pod naším: neviditelné a mimo obrazovku =====
-- Okno zůstane otevřené (zavřením by se zavřela aukce / profese), jen ho nevidíš a kurzor na něj nesjede.
-- Hra okna občas sama přerovná (otevření bagu…) -> jeden společný háček je uklidí znovu.
local hidden = {}   -- [okno] = funkce „pořád schovávat?“ (nebo true)
local hideHooked = false
local function park(f)
  f:ClearAllPoints()
  f:SetPoint("TOPRIGHT", UIParent, "TOPLEFT", -100, 0)
end
function FH.HideOffscreen(f, hide, stillFn)
  if type(f) ~= "table" or not f.SetAlpha then return end
  if hide then
    hidden[f] = stillFn or true
    f:SetAlpha(0)
    pcall(f.SetClampedToScreen, f, false)
    park(f)
    if not hideHooked and hooksecurefunc then
      hideHooked = true
      pcall(hooksecurefunc, "UpdateUIPanelPositions", function()
        for w, still in pairs(hidden) do
          if still == true or still() then park(w) end
        end
      end)
    end
  elseif hidden[f] then
    hidden[f] = nil
    f:SetAlpha(1)
    pcall(f.SetClampedToScreen, f, true)
    if UpdateUIPanelPositions then pcall(UpdateUIPanelPositions, f) end
  end
end
function FH.IsHiddenOffscreen(f) return hidden[f] ~= nil end

-- ===== kurzor ovladače (ConsolePort) =====
-- Dokud je otevřené některé naše okno přes celou obrazovku („vlastník“), nechat v seznamu oken kurzoru
-- (ConsolePortUIStackHandler) jen naše okna: ostatní viditelná dočasně vyřadit, i ta otevřená potom (háček na
-- UpdateFrames). Když se zavře poslední naše okno (nebo při odhlášení), vrátit. Bez ConsolePortu nic.
local cp = { owners = {}, off = nil, hooked = false, busy = false }
local function cpSuppress(CS)
  if cp.busy or not cp.off then return end
  cp.busy = true
  local ok, list = pcall(function() return { CS:GetVisibleCursorFrames() } end)
  local changed = false
  if ok then
    for _, f in ipairs(list) do
      if type(f) == "table" and not cp.owners[f] and not cp.off[f] then
        if pcall(CS.SetFrame, CS, f, false) then cp.off[f] = true; changed = true end
      end
    end
  end
  if changed then pcall(CS.UpdateFrames, CS) end
  cp.busy = false
end
function FH.CursorFocus(owner, on)
  local CS = _G.ConsolePortUIStackHandler
  if not (owner and CS and CS.SetFrame and CS.GetVisibleCursorFrames) then return false end
  if on then
    if not cp.owners[owner] then
      cp.owners[owner] = true
      if cp.off and cp.off[owner] then cp.off[owner] = nil end   -- vyřadilo ho jiné naše okno
      pcall(CS.SetFrame, CS, owner, true)
    end
    cp.off = cp.off or {}
    if not cp.hooked and hooksecurefunc then
      cp.hooked = true
      pcall(hooksecurefunc, CS, "UpdateFrames", function() cpSuppress(CS) end)
    end
    cpSuppress(CS)
  elseif cp.owners[owner] then
    cp.owners[owner] = nil
    if not next(cp.owners) and cp.off then
      local back = cp.off
      cp.off = nil
      for f in pairs(back) do pcall(CS.SetFrame, CS, f, true) end
      pcall(CS.UpdateFrames, CS)
    end
  end
  return true
end
-- odhlášení: vrátit všechno dřív, než si ConsolePort uloží nastavení
function FH.CursorReleaseAll()
  for owner in pairs(cp.owners) do FH.CursorFocus(owner, false) end
end

-- ===== přes celou obrazovku: měřítko tak, aby okno w×h vyplnilo okno hry, uprostřed =====
function FH.FitScale(f, w, h)
  if not (f and UIParent and UIParent.GetWidth) then return false end
  local function num(v) return type(v) == "number" and v or 0 end
  local uw, uh = num(UIParent:GetWidth()), num(UIParent.GetHeight and UIParent:GetHeight())
  w, h = num(w), num(h)
  if uw <= 0 or uh <= 0 or w <= 0 or h <= 0 then return false end
  f:SetScale(math.min(uw / w, uh / h) * 0.995)
  f:ClearAllPoints()
  f:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
  return true
end

-- ===== komponenta: karty (4.12. – první z jednotných komponent) =====
-- Rozcestník jako v okně aukce: sekce (nadpis) -> karty (název, skill s pruhem, počty) -> klik rozbalí podkarty
-- (pohledy: Recepty, Plán na skill…). Karta bez podkaret s onClick = odkaz. Použití: aukce (Profese), okno
-- Profese, hlavní okno (záložka Profese).
--   local L = FH.CardList(parent, šířka, výška, { wheel = true })   -- L.box = ScrollFrame (umístit SetPoint)
--   L:Render(sections, follow)  sections = { { title, cards = { card… } } }
--     card = { key, title, rank, max, stats, act, open, onToggle(card, open), onClick, focus,
--              subs = { { key, title, text, accent = { r, g, b }, onClick, focus } } }
--   L:ScrollBy(px), L:Text(key), L:Find(key)  (follow = posunout na zvýrazněné)
FH.CardListMT = {}
FH.CardListMT.__index = FH.CardListMT
local function cardH(fs, dflt)
  local h = fs and fs.GetStringHeight and fs:GetStringHeight()
  return (type(h) == "number" and h > 0) and h or dflt
end

function FH.CardList(parent, w, h, opts)
  local L = setmetatable({ cards = {}, heads = {}, scroll = 0, w = w, viewH = h, contentH = 0 }, FH.CardListMT)
  local sf = CreateFrame("ScrollFrame", nil, parent)
  sf:SetSize(w, h)
  local ch = CreateFrame("Frame", nil, sf)
  ch:SetSize(w, 10)
  pcall(sf.SetScrollChild, sf, ch)
  if opts and opts.wheel then
    pcall(sf.EnableMouseWheel, sf, true)
    sf:SetScript("OnMouseWheel", function(_, d) L:ScrollBy(-d * 60) end)
  end
  L.box, L.child = sf, ch
  return L
end

local function newSub(parent)
  local s = CreateFrame("Button", nil, parent)
  s.isSub = true
  s.bg = s:CreateTexture(nil, "BACKGROUND"); s.bg:SetAllPoints(); s.bg:SetColorTexture(0.22, 0.16, 0.07, 0.9)
  s.accent = s:CreateTexture(nil, "BORDER")
  s.accent:SetPoint("TOPLEFT", 0, 0); s.accent:SetPoint("BOTTOMLEFT", 0, 0); s.accent:SetWidth(3)
  s.sel = s:CreateTexture(nil, "ARTWORK"); s.sel:SetAllPoints(); s.sel:SetColorTexture(1, 0.82, 0, 0.25); s.sel:Hide()
  local hl = s:CreateTexture(nil, "HIGHLIGHT"); hl:SetAllPoints(); hl:SetColorTexture(1, 1, 1, 0.10)
  s.title = s:CreateFontString(nil, "OVERLAY", "FHFontNormal")
  s.title:SetPoint("TOPLEFT", 12, -8); s.title:SetJustifyH("LEFT"); s.title:SetWordWrap(false)
  s.text = s:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
  s.text:SetPoint("TOPLEFT", s.title, "BOTTOMLEFT", 0, -4); s.text:SetJustifyH("LEFT"); s.text:SetWordWrap(true)
  s.text:SetTextColor(0.75, 0.75, 0.75)
  pcall(s.text.SetMaxLines, s.text, 2)
  s:SetScript("OnClick", function(self) if self.data and self.data.onClick then self.data.onClick(self.data) end end)
  return s
end

local function newCard(parent)
  local c = CreateFrame("Frame", nil, parent)
  c.bg = c:CreateTexture(nil, "BACKGROUND"); c.bg:SetAllPoints(); c.bg:SetColorTexture(0.10, 0.08, 0.05, 0.92)
  c.edge = c:CreateTexture(nil, "BORDER")
  c.edge:SetPoint("TOPLEFT", 0, 0); c.edge:SetPoint("BOTTOMLEFT", 0, 0); c.edge:SetWidth(4)
  c.edge:SetColorTexture(1, 0.82, 0, 0.8)
  local h = CreateFrame("Button", nil, c)
  h.isSub = false
  h:SetPoint("TOPLEFT", 0, 0); h:SetPoint("TOPRIGHT", 0, 0)
  local hl = h:CreateTexture(nil, "HIGHLIGHT"); hl:SetAllPoints(); hl:SetColorTexture(1, 1, 1, 0.08)
  h.sel = h:CreateTexture(nil, "ARTWORK"); h.sel:SetAllPoints(); h.sel:SetColorTexture(1, 0.82, 0, 0.22); h.sel:Hide()
  h.tog = h:CreateTexture(nil, "OVERLAY"); h.tog:SetSize(20, 20); h.tog:SetPoint("TOPLEFT", 14, -12)
  h.title = h:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
  h.title:SetPoint("TOPLEFT", 44, -10); h.title:SetJustifyH("LEFT"); h.title:SetWordWrap(false)
  h.rank = h:CreateFontString(nil, "OVERLAY", "FHFontHighlightLarge")
  h.rank:SetPoint("LEFT", h.title, "RIGHT", 14, 0)
  h.barBg = h:CreateTexture(nil, "ARTWORK"); h.barBg:SetSize(160, 8); h.barBg:SetColorTexture(0, 0, 0, 0.6)
  h.barBg:SetPoint("LEFT", h.rank, "RIGHT", 14, 0)
  h.bar = h:CreateTexture(nil, "OVERLAY"); h.bar:SetHeight(8); h.bar:SetColorTexture(0.25, 0.75, 0.25, 0.9)
  h.bar:SetPoint("LEFT", h.barBg, "LEFT", 0, 0)
  h.stats = h:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
  h.stats:SetPoint("TOPLEFT", h.title, "BOTTOMLEFT", 0, -4); h.stats:SetJustifyH("LEFT"); h.stats:SetWordWrap(false)
  h.stats:SetTextColor(0.7, 0.7, 0.7)
  h.act = h:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
  h.act:SetPoint("RIGHT", h, "RIGHT", -16, 0)
  h:SetScript("OnClick", function(self)
    local d = self.data
    if not d then return end
    if d.onClick then d.onClick(d)
    elseif d.onToggle then d.onToggle(d, not self.isOpen) end
  end)
  c.head, c.subs = h, {}
  return c
end

local ACCENT_DEFAULT = { 1, 0.82, 0 }
function FH.CardListMT:Render(sections, follow)
  local tx = FH.tx
  local W = self.w - 4
  local PAD, GAP, PER = 12, 10, 4
  local subW = math.floor((W - 2 * PAD - (PER - 1) * GAP) / PER)
  local y, nh, nc = 0, 0, 0
  local fTop, fBot
  for _, sec in ipairs(sections or {}) do
    if sec.title then
      nh = nh + 1
      local hd = self.heads[nh]
      if not hd then
        hd = self.child:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
        hd:SetJustifyH("LEFT")
        self.heads[nh] = hd
      end
      hd:ClearAllPoints(); hd:SetPoint("TOPLEFT", 6, -y - 4)
      hd:SetText(tx(sec.title))
      hd:Show()
      y = y + cardH(hd, 20) + 12
    end
    for _, cd in ipairs(sec.cards or {}) do
      nc = nc + 1
      local c = self.cards[nc] or newCard(self.child)
      self.cards[nc] = c
      local h = c.head
      h.data = cd
      local hasSubs = cd.subs and #cd.subs > 0 and not cd.onClick
      local open = hasSubs and cd.open and true or false
      h.isOpen = open
      if hasSubs then
        h.tog:SetTexture(open and "Interface\\Buttons\\UI-MinusButton-Up" or "Interface\\Buttons\\UI-PlusButton-Up")
        h.tog:Show()
      else
        h.tog:Hide()
      end
      h.title:SetText(tx(cd.title or ""))
      local rank, max = tonumber(cd.rank), tonumber(cd.max)
      if rank and max then
        h.rank:SetText(tx(rank .. "/" .. max)); h.rank:Show(); h.barBg:Show()
        local frac = max > 0 and math.max(0, math.min(1, rank / max)) or 0
        h.bar:SetWidth(math.max(1, 160 * frac)); h.bar:SetShown(frac > 0)
      else
        h.rank:Hide(); h.barBg:Hide(); h.bar:Hide()
      end
      h.stats:SetText(tx(cd.stats or ""))
      h.act:SetText(tx(cd.act or (hasSubs and (open and "|cff888888sbalit|r" or "|cffffd200rozbalit|r"))
        or (cd.onClick and "|cffffd200otevřít >|r") or ""))
      h.sel:SetShown(cd.focus and true or false)
      if cd.focus then fTop = y end
      local headH = math.max(52, cardH(h.title, 20) + cardH(h.stats, 16) + 22)
      h:SetHeight(headH)
      local chh = headH
      for _, s in ipairs(c.subs) do s:Hide() end
      if open then
        local col, rowH, subTop = 0, 0, headH
        for i, sd in ipairs(cd.subs) do
          local s = c.subs[i] or newSub(c)
          c.subs[i] = s
          s.data = sd
          s.title:SetText(tx(sd.title or "")); s.title:SetWidth(subW - 20)
          s.text:SetText(tx(sd.text or "")); s.text:SetWidth(subW - 20)
          local ac = sd.accent or ACCENT_DEFAULT
          s.accent:SetColorTexture(ac[1], ac[2], ac[3], 0.9)
          rowH = math.max(rowH, math.max(58, cardH(s.title, 16) + cardH(s.text, 30) + 22))
          s.sel:SetShown(sd.focus and true or false)
          s:ClearAllPoints()
          s:SetPoint("TOPLEFT", PAD + col * (subW + GAP), -subTop)
          s:SetWidth(subW)
          s:Show()
          if sd.focus then fTop = y + subTop end
          col = col + 1
          if col >= PER or i == #cd.subs then
            for j = i - col + 1, i do c.subs[j]:SetHeight(rowH) end
            subTop = subTop + rowH + GAP
            col, rowH = 0, 0
          end
        end
        chh = subTop + PAD - GAP
      end
      if fTop and not fBot then fBot = y + chh end
      c:ClearAllPoints(); c:SetPoint("TOPLEFT", 2, -y); c:SetSize(W, chh)
      c:Show()
      y = y + chh + 8
    end
  end
  for i = nh + 1, #self.heads do self.heads[i]:Hide() end
  for i = nc + 1, #self.cards do self.cards[i]:Hide() end
  self.child:SetHeight(math.max(10, y))
  self.contentH = y
  if follow and fTop then
    if fTop < self.scroll then self.scroll = fTop
    elseif (fBot or fTop) > self.scroll + self.viewH then self.scroll = (fBot or fTop) - self.viewH end
  end
  self:ScrollBy(0)
end

-- posun o px bodů (0 = jen hlídat meze); vrací, jestli se něco změnilo
function FH.CardListMT:ScrollBy(px)
  local maxS = math.max(0, (self.contentH or 0) - self.viewH)
  local before = self.scroll or 0
  self.scroll = math.max(0, math.min(maxS, before + (px or 0)))
  pcall(self.box.SetVerticalScroll, self.box, self.scroll)
  if self.onScroll then self.onScroll(self, maxS) end
  return self.scroll ~= before
end

function FH.CardListMT:MaxScroll() return math.max(0, (self.contentH or 0) - self.viewH) end

-- tlačítko karty / podkarty s daným klíčem (jen viditelné)
function FH.CardListMT:Find(key)
  for _, c in ipairs(self.cards) do
    if c:IsShown() then
      local d = c.head.data
      if d and d.key == key then return c.head, d end
      for _, s in ipairs(c.subs) do
        if s:IsShown() and s.data and s.data.key == key then return s, s.data end
      end
    end
  end
end

function FH.CardListMT:Text(key)
  local b = self:Find(key)
  if not b then return nil end
  local second = b.isSub and b.text or b.stats
  return (b.title._text or "") .. " | " .. (second and second._text or "")
end

--[[
  smbx2compat core: stands in for LunaDll.dll. SMBX2's ffi_*.lua files declare
  the DLL's exports with ffi.cdef and call them through ffi.load("LunaDll.dll");
  boot.lua hands them this table instead, so those files run unmodified.

  Exports are implemented in Lua over the engine's xtech_* bindings. Their C
  side is LunaDll/LuaMain/LuaProxyFFI*.cpp in the LunaLua source. An export we
  don't have yet logs once when called and returns nil.
]]

local core = __smbx2core
local ffi = require("ffi")

local dll = {}


----------------------
-- ffi_misc.lua     --
----------------------

-- Misc.GetKeyState reads this array directly (Windows virtual-key codes; 0x80
-- while held, as GetKeyboardState gives LunaLua). boot.lua's __xtech_onKey
-- sets it from the engine's key events.
local keyStates
local function getKeyStates()
    keyStates = keyStates or ffi.new("unsigned char[256]")
    return keyStates
end
function dll.LunaLuaGetKeyStateArray()
    return getKeyStates()
end
function core.setKeyState(vk, down)
    if vk >= 0 and vk <= 255 then
        getKeyStates()[vk] = down and 0x80 or 0
    end
end

-- Milliseconds per engine tick. TheXTech runs SMBX's 64.1 fps, like LunaLua's default.
local frameTimingMs = 15.6
function dll.LunaLuaGetFrameTiming()
    return frameTimingMs
end

-- GameData: a string scripts keep for the whole episode. It lives in the
-- engine (xtech_misc_*GameData) because each level gets a new Lua state.
function dll.LunaLuaSetGameData(dataPtr, dataLen)
    xtech_misc_setGameData(ffi.string(dataPtr, dataLen))
end

-- GameDataStruct is { int len; char data[0]; }: build it in one buffer, kept
-- alive until ffi_misc hands it back to LunaLuaFreeReturnedGameData
local returnedGameData = {}
function dll.LunaLuaGetGameData()
    local data = xtech_misc_getGameData()
    local buf = ffi.new("uint8_t[?]", ffi.sizeof("int") + #data)
    local ret = ffi.cast("GameDataStruct*", buf)
    ret.len = #data
    ffi.copy(ret.data, data, #data)
    returnedGameData[tostring(ret)] = buf
    return ret
end

function dll.LunaLuaFreeReturnedGameData(ptr)
    returnedGameData[tostring(ptr)] = nil
end

-- Misc._getDefine: LunaLua patches these SMBX constants (coin values, grab
-- rules, ...) into the game. The engine behaves as their defaults, which
-- defines.lua sets first; we remember them so reads return what was set, and
-- only a later change is reported (it doesn't reach the engine).
local defines = {}
local function defineAccessor(name)
    local field, kind = string.match(name, "^LunaLua_Defines__(.+)__([gs]et)$")
    if not field then
        return nil
    end
    if kind == "get" then
        return function()
            return defines[field] or 0
        end
    end
    return function(value)
        if defines[field] ~= nil and defines[field] ~= value then
            core.missingAPI("Defines." .. field .. " changed (kept, not applied to the engine)")
        end
        defines[field] = value
    end
end

-- LunaLua writes whitelisted Defines addresses here once mem() is locked down;
-- false makes defines.lua write them through mem(), which reaches the engine
function dll.LunaLua_Defines_mem_set(address, value)
    return false
end

-- Lava that hurts instead of killing; off unless a script turns it on
local weakLava = false
function dll.LunaLuaSetWeakLava(value)
    if value then
        core.missingAPI("weak lava")
    end
    weakLava = value and true or false
end

function dll.LunaLuaGetWeakLava()
    return weakLava
end

function dll.LunaLuaSetWindowTitle(name)
    xtech_misc_setWindowTitle(ffi.string(name))
end

-- The engine keeps its own icon
function dll.LunaLuaSetWindowIcon(img, iconType)
end

function dll.LunaLuaIsFullscreen()
    return xtech_misc_isFullscreen()
end

-- LunaLua's fix for NPCs respawning in view; the engine has its own, always on
function dll.LunaLuaSetNPCRespawnBugFix(enable)
end

function dll.LunaLuaRumbleSelectedController(playerNum, ms, strength)
    xtech_misc_rumble(tonumber(playerNum) or 0, tonumber(ms) or 0, tonumber(strength) or 0)
end

-- Analog stick of the player's controller, -32768..32767 per axis.
-- TODO: from the engine's controls; centered until then.
function dll.LunaLuaGetSelectedControllerStickPosition(playerNum)
    return ffi.new("StickPos")
end

-- Matches inputConfig1/2 (classes.lua), which say keyboard. ffi.string takes a Lua string.
function dll.LunaLuaGetSelectedControllerName(playerNum)
    return "Keyboard"
end


----------------------
-- ffi_graphics.lua --
----------------------
-- Drawing goes to the engine's draw queue (script/src/xtech_lua_draw.cpp), which
-- draws each script draw where its render priority falls among the engine's
-- objects. Shaders are translated by glsl.lua and compiled by the engine;
-- capture buffers are the engine's render targets. Clip planes aren't drawn yet.

-- The engine's C functions, called through the FFI so LuaJIT can compile the
-- calls. Cast on first call: ffi_graphics.lua declares their argument types
-- after this file loads.
local function engineFunction(name, ctype, address)
    dll[name] = function(...)
        local f = ffi.cast(ctype, address)
        dll[name] = f
        return f(...)
    end
end

-- Arrays ffi_graphics fills for FFI_GLDraw, which frees them (malloc, as in LunaLua)
dll.LunaLuaAlloc = ffi.cast("void *(*)(size_t)", __xtech_ffiAlloc)
engineFunction("FFI_GLDraw", "void (*)(const FFI_GL_Draw_Cmd*)", __xtech_ffiGLDraw)
engineFunction("FFI_ImageDraw",
    "void (*)(LunaImageRef*, double, double, double, double, double, double, double, float, bool)",
    __xtech_ffiImageDraw)
engineFunction("FFI_TextDraw", "void (*)(const char*, int, int, int, double, bool)", __xtech_ffiTextDraw)

-- SMBX2 libraries that draw backgrounds (paralx2), BGOs (betterbgo), sizable
-- blocks (sizable) or the HUD themselves switch the engine's drawing off.
-- Numbers: XTechLuaVanillaDraw in script/include/xtech_lua_draw.h.
function dll.LunaLuaSetBackgroundRenderFlag(val)
    xtech_gfx_setVanilla(0, val)
end

function dll.LunaLuaSetBGORenderFlag(val)
    xtech_gfx_setVanilla(1, val)
end

function dll.LunaLuaSetSizableRenderFlag(val)
    xtech_gfx_setVanilla(2, val)
end

function dll.FFI_GraphicsActivateHud(activate)
    xtech_gfx_setVanilla(3, activate)
end

function dll.FFI_GraphicsIsHudActivated()
    return xtech_gfx_getVanilla(3)
end

function dll.FFI_GraphicsIsSoftwareGL()
    return false
end

-- OpenGL limits scripts can check before using shader features. Zeroed
-- (empty strings, no features) except the version, so feature checks fail
-- safely. Kept in an upvalue so the struct outlives the call; created on first
-- use because ffi_graphics.lua declares the type after this file loads.
local glConstants
function dll.FFI_GraphicsGetConstants()
    if not glConstants then
        glConstants = ffi.new("GLConstants")
        glConstants.iMAJOR_VERSION = 2
        glConstants.iMINOR_VERSION = 1
        glConstants.iMAX_TEXTURE_SIZE = 4096
    end
    return glConstants
end

-- Images: a LunaImageRef* is the engine's number for a loaded picture (from 1,
-- so never NULL). The engine shares one picture among loads of the same file,
-- like LunaLua's image cache (SMATRS loads its dialogue fonts every frame).
-- This table keeps each one's path, and its pixels once a script reads them.
local images = {}

local function newImage(path, sizeOut)
    local id, w, h = xtech_gfx_imageLoad(path)
    if not id then
        return nil
    end
    images[id] = { path = path, w = w, h = h }
    if sizeOut ~= nil then
        sizeOut[0] = w
        sizeOut[1] = h
    end
    return ffi.cast("LunaImageRef*", id)
end

function dll.FFI_ImageLoad(filename, sizeOut)
    -- Like LunaLua: relative paths are in the level's folder
    filename = core.normalize(filename)
    if string.sub(filename, 1, 1) ~= "/" then
        filename = core.customPath .. filename
    end
    local path = core.resolve(filename)
    -- NULL, not nil: ffi_graphics passes the result to ffi.gc either way
    return path and newImage(path, sizeOut) or ffi.cast("LunaImageRef*", nil)
end

local function imageAt(ref)
    return images[tonumber(ffi.cast("uintptr_t", ref))]
end

function dll.FFI_ImageFree(img)
    local id = tonumber(ffi.cast("uintptr_t", img))
    images[id] = nil
    xtech_gfx_imageFree(id)
end

-- LunaLua returns the pixel buffer's address as a uint32 and ffi_graphics casts
-- it to uint32_t*; returning the pointer itself works the same here (and on 64-bit).
-- Decoded on first use and kept with the image.
function dll.FFI_ImageGetDataPtr(img)
    local image = imageAt(img)
    if not image then
        return nil
    end
    if not image.pixels then
        local data = xtech_misc_imagePixels(image.path)
        if #data ~= image.w * image.h * 4 then
            core.warn("couldn't read pixels of " .. image.path)
            return nil
        end
        image.pixels = ffi.new("uint32_t[?]", image.w * image.h)
        ffi.copy(image.pixels, data, #data)
    end
    return image.pixels
end

-- Graphics.sprites: images by sprite name. Built-in names ("npc-1") live in
-- graphics/<prefix>/, extra ones registered by libraries in graphics/<folder>/;
-- the level and episode folders override both (ImageLoader::GetByName).
-- Overrides set by scripts are kept here, and the engine draws its own sprites
-- ("block-760" -> category "block", ID 760) with them (SpriteOverride_Set).
local extraSprites = {}
local spriteOverrides = {}
local engineSprites = {
    block = true, npc = true, effect = true, background = true, background2 = true,
    yoshib = true, yoshit = true, mario = true, luigi = true, peach = true, toad = true, link = true,
}

function dll.FFI_RegisterExtraSprite(folderName, name)
    if extraSprites[name] == nil then
        extraSprites[name] = folderName
    end
end

function dll.FFI_SetSpriteOverride(name, img)
    local image = img ~= nil and imageAt(img) or nil
    spriteOverrides[name] = image

    if extraSprites[name] then
        return -- drawn by scripts only, which ask FFI_GetSpriteOverride
    end
    local category, id = string.match(name, "^(.-)%-(%d+)$")
    if not engineSprites[category] then
        if image then
            core.missingAPI("sprite overrides of " .. string.match(name, "^%a*") .. " (kept, not drawn)")
        end
    elseif not xtech_gfx_setSpriteOverride(category, tonumber(id), image and image.path) and image then
        core.missingAPI("sprite overrides past the engine's IDs (kept, not drawn)")
    end
end

function dll.FFI_GetSpriteOverride(name, sizeOut)
    local override = spriteOverrides[name]
    if override then
        return newImage(override.path, sizeOut)
    end
    local file = name .. ".png"
    local path
    local folder = extraSprites[name]
    if folder then
        path = core.resolve(core.customPath .. file) or core.resolve(core.episodePath .. file)
            or core.resolve(core.smbxPath .. "/graphics/" .. folder .. "/" .. file)
    else
        path = Misc.resolveGraphicsFile(file)
        path = path and core.normalize(path)
    end
    -- NULL for IDs with no graphic (callers walk every ID up to the maximum)
    return path and newImage(path, sizeOut) or ffi.cast("LunaImageRef*", nil)
end

local nextHandle = 1
local function newHandle(ctype)
    local h = ffi.cast(ctype, nextHandle)
    nextHandle = nextHandle + 1
    return h
end

local function handleKey(h)
    return tonumber(ffi.cast("uintptr_t", h))
end

-- Shaders: compiled by the engine from glsl.lua's translation; their variable
-- lists come from GL, as in LunaLua. Scripts such as darkness.lua need a
-- compiled shader and its variables right away, and an error there stops every
-- later onStart handler, so a shader that doesn't compile here (a gap in the
-- translation, or no shader support) still reports success, with the
-- variables read from its source, and draws without it.
local shaders = {}
local glslHeader = xtech_gfx_shaderHeader()

-- GLSL type -> GL type enum
local glslTypes = {
    float = 0x1406, vec2 = 0x8B50, vec3 = 0x8B51, vec4 = 0x8B52,
    int = 0x1404, ivec2 = 0x8B53, ivec3 = 0x8B54, ivec4 = 0x8B55,
    uint = 0x1405, uvec2 = 0x8DC6, uvec3 = 0x8DC7, uvec4 = 0x8DC8,
    bool = 0x8B56, bvec2 = 0x8B57, bvec3 = 0x8B58, bvec4 = 0x8B59,
    mat2 = 0x8B5A, mat3 = 0x8B5B, mat4 = 0x8B5C,
    mat2x2 = 0x8B5A, mat3x3 = 0x8B5B, mat4x4 = 0x8B5C,
    mat2x3 = 0x8B65, mat2x4 = 0x8B66, mat3x2 = 0x8B67,
    mat3x4 = 0x8B68, mat4x2 = 0x8B69, mat4x3 = 0x8B6A,
    sampler1D = 0x8B5D, sampler2D = 0x8B5E, sampler3D = 0x8B5F, samplerCube = 0x8B60,
    sampler1DShadow = 0x8B61, sampler2DShadow = 0x8B62, sampler2DRect = 0x8B63,
}
local qualifiers = { lowp = true, mediump = true, highp = true, const = true,
                     flat = true, smooth = true, noperspective = true }

-- "[8]" -> 8; sizes are numbers once SMBX2's preprocessor has run, but allow
-- simple arithmetic
local function arraySize(spec)
    local expr = string.match(spec, "^%[(.*)%]$")
    if expr == nil or expr == "" then
        return nil
    end
    -- "128*16 >> 2" (SMATRS's map terrain): a 1 there made SMBX2 refuse its
    -- 3072 values ("expected 1 values") when the shader didn't compile
    local n = core.glsl.evalSize(expr)
    if n then
        return n
    end
    return 1
end

-- Drops initializers ("= vec2(1.0, 2.0)") while splitting declarators at commas
local function declarators(text)
    local list, depth, start, skipping = {}, 0, 1, false
    for i = 1, #text + 1 do
        local c = string.sub(text, i, i)
        if c == "(" then
            depth = depth + 1
        elseif c == ")" then
            depth = depth - 1
        elseif (c == "," and depth == 0) or c == "" then
            list[#list + 1] = string.match(string.sub(text, start, i - 1), "^%s*([^=]-)%s*=") or
                              string.match(string.sub(text, start, i - 1), "^%s*(.-)%s*$")
            start = i + 1
        end
    end
    return list
end

local function parseVariables(source, keywords, varInfoType, out)
    source = string.gsub(source, "/%*.-%*/", " ")
    source = string.gsub(source, "//[^\n]*", "")
    source = string.gsub("\n" .. source, "\n%s*#[^\n]*", "\n")
    for statement in string.gmatch(source, "[^;{}]+") do
        local words = string.match(statement, "^%s*(.-)%s*$")
        local first, rest = string.match(words, "^(%a+)%s+(.*)$")
        if first and keywords[first] then
            -- skip precision/interpolation qualifiers, then the type
            local typeName
            repeat
                typeName, rest = string.match(rest, "^([%w_]+)%s*(.*)$")
            until typeName == nil or not qualifiers[typeName]
            local glType = typeName and glslTypes[typeName]
            if glType then
                -- GLSL 1.20 also allows the array size on the type: "mat3x4 [8] lights"
                local typeArray, after = string.match(rest, "^(%b[])%s*(.*)$")
                if typeArray then
                    rest = after
                end
                for _, decl in ipairs(declarators(rest)) do
                    local name, spec = string.match(decl, "^([%a_][%w_]*)%s*(%b[])$")
                    name = name or string.match(decl, "^([%a_][%w_]*)$")
                    if name then
                        local count = arraySize(spec or typeArray or "")
                        local entry = {
                            varInfoType = varInfoType,
                            id = #out,
                            arrayCount = count or 1,
                            type = glType,
                            name = count and (name .. "[0]") or name,
                            rawName = name,
                            arrayDepth = count and 1 or 0,
                        }
                        out[#out + 1] = entry
                    end
                end
            end
        end
    end
    return out
end

local function sourceVariables(vertexSource, fragmentSource)
    local uniforms = parseVariables(vertexSource, { uniform = true }, 1, {})
    local seen = {}
    for _, u in ipairs(uniforms) do
        seen[u.rawName] = true
    end
    for _, u in ipairs(parseVariables(fragmentSource, { uniform = true }, 1, {})) do
        if not seen[u.rawName] then
            u.id = #uniforms
            uniforms[#uniforms + 1] = u
        end
    end
    return uniforms, parseVariables(vertexSource, { attribute = true, ["in"] = true }, 0, {})
end

-- GL's active variables, shaped like LunaLua's GLShaderVariableInfo
local function engineVariables(key, attributes)
    local out = {}
    for _, v in ipairs(xtech_gfx_shaderVariables(key, attributes) or {}) do
        local name = core.glsl.scriptName(v.name)
        if name then
            local _, depth = string.gsub(name, "%[%d*%]", "")
            out[#out + 1] = {
                varInfoType = attributes and 0 or 1,
                id = v.location,
                arrayCount = v.size,
                type = v.type,
                name = name,
                rawName = string.match(name, "^[^%[]*"),
                arrayDepth = depth,
            }
        end
    end
    return out
end

-- First lines of a shader, to say which one failed
local function shaderLabel(source)
    local lines = {}
    for line in string.gmatch(source, "[^\n]+") do
        line = string.match(line, "^%s*(.-)%s*$")
        if line ~= "" and not string.find(line, "^#") then
            lines[#lines + 1] = line
            if #lines == 3 then
                break
            end
        end
    end
    return table.concat(lines, " | ")
end

-- Shader sources each level would build again: SMBX2 caches its preprocessor's
-- output and LunaLua its compiled programs, but only in the level's Lua state,
-- and each level starts a new one. Results are kept for the session in the
-- engine (xtech_misc_sessionCache*), so a warm level load skips the preprocessor
-- (pure-Lua LPeg, ~0.4 s of the map's load) and the translation.
local cacheGet, cacheSet, fileStamp = xtech_misc_sessionCacheGet, xtech_misc_sessionCacheSet, xtech_misc_fileStamp

-- What a file #include name leads to now: "name\1path\1stamp"
local function includeRecord(name, path)
    local real = path and core.resolve(path)
    return name .. "\1" .. tostring(path) .. "\1" .. tostring(real and fileStamp(real))
end

-- patches.lua wraps ffi_graphics.lua's shader_preprocessor.execute with this.
-- A kept result is used while each file its #includes read resolves to the
-- same file, unchanged (patches.lua has parser.include report them).
function core.cachedShaderPreprocessor(pp)
    local execute = pp.execute
    if not (pp.macros and pp.macros.parse) then
        return execute -- no preprocessor (no LPeg): sources pass through
    end

    local includes -- this run's includes, while one runs
    function pp.onInclude(name, path)
        if includes then
            includes[#includes + 1] = includeRecord(name, path)
        end
    end

    local function resolveInclude(name)
        if string.match(name, "^[A-Za-z]:") then
            return name
        end
        return Misc.resolveFile(name)
    end

    local function stillValid(header)
        for record in string.gmatch(header, "[^\3]+") do
            local name = string.match(record, "^([^\1]*)")
            if includeRecord(name, resolveInclude(name)) ~= record then
                return false
            end
        end
        return true
    end

    return function(source, macrolist, ...)
        if type(source) ~= "string" then
            return execute(source, macrolist, ...)
        end
        -- macros as the GLSL text they become, in a fixed order
        local ok, key = pcall(function()
            local names = {}
            for k in pairs(macrolist or {}) do
                names[#names + 1] = tostring(k)
            end
            table.sort(names)
            local parts = {"pp", source}
            for _, k in ipairs(names) do
                parts[#parts + 1] = k .. "=" .. pp.macros.parse(macrolist[k])
            end
            return table.concat(parts, "\0")
        end)
        if not ok then
            return execute(source, macrolist, ...)
        end

        local kept = cacheGet(key)
        if kept then
            local header, parsed = string.match(kept, "^(.-)\2(.*)$")
            if parsed and stillValid(header) then
                return parsed
            end
        end

        includes = {}
        local done, parsed = pcall(execute, source, macrolist, ...)
        local used = includes
        includes = nil
        if not done then
            error(parsed, 0)
        end
        -- an earlier run in this state may have answered from SMBX2's own
        -- cache, without reading its includes
        if type(parsed) == "string" and (#used > 0 or not string.find(source, "include", 1, true)) then
            cacheSet(key, table.concat(used, "\3") .. "\2" .. parsed)
        end
        return parsed
    end
end

function dll.FFI_ShaderFromStrings(vertexSource, fragmentSource)
    local h = newHandle("FFI_ShaderObjRef*")
    shaders[handleKey(h)] = { vertex = vertexSource or "", fragment = fragmentSource or "" }
    return h
end

function dll.FFI_ShaderFree(obj)
    local key = handleKey(obj)
    shaders[key] = nil
    xtech_gfx_shaderFree(key)
end

-- A shader's uniform array sizes ("variants[128*96 >> 2], ...") and MAX_*
-- defines: scripts that retry smaller after an over-limit failure change
-- these, so the log can tell each try apart and say which one fit
local function sizeDefines(source)
    local found = {}
    for name, value in string.gmatch(source, "#define%s+(MAX_[%w_]+)%s+(%d+)") do
        found[#found + 1] = name .. "=" .. value
    end
    for size, name in string.gmatch(source, "uniform%s+[%w_]+%s*%[([^%]]+)%]%s*([%w_]+)") do
        found[#found + 1] = name .. "[" .. size .. "]"
    end
    for name, size in string.gmatch(source, "uniform%s+[%w_]+%s+([%w_]+)%s*%[([^%]]+)%]") do
        found[#found + 1] = name .. "[" .. size .. "]"
    end
    return table.concat(found, ", ")
end
local overLimitLabels = {}

-- Debugging: text swaps in shader sources as SMBX2 hands them over, before
-- translation: { {find = "...", replace = "...", only = "..."}, ... } (plain
-- text; only: the swap is made only in sources that contain it). A debug
-- file (SMBX2COMPAT_DEBUG, or smbx2compat-debug.lua in the user folder) may
-- replace the list; scripts that build their shaders in onStart see it.
core.shaderPatches = {}
local patchesLogged = {}

local function patchShader(source)
    for i, p in ipairs(core.shaderPatches or {}) do
        local at = p.find and (not p.only or string.find(source, p.only, 1, true)) and
                   string.find(source, p.find, 1, true)
        if at then
            source = string.sub(source, 1, at - 1) .. (p.replace or "") .. string.sub(source, at + #p.find)
            if not patchesLogged[p.find] then
                patchesLogged[p.find] = true
                core.log("shader patch " .. i .. " applied in " .. shaderLabel(source))
            end
        end
    end
    return source
end

local function compileShader(key)
    local s = shaders[key]

    local ok, err = false, "this renderer has no shaders"
    if glslHeader then
        local vs, fs, inits
        local vertex, fragment = patchShader(s.vertex), patchShader(s.fragment)
        local cacheKey = "glsl\0" .. vertex .. "\0" .. fragment
        local kept = cacheGet(cacheKey)
        if kept then
            vs, fs, inits = string.match(kept, "^(.-)%z(.-)%z(.*)$")
            ok, err = xtech_gfx_shaderCompile(key, vs, fs, inits)
        else
            local dropped, packed, conversions
            vs, fs, inits, dropped, packed, conversions = core.glsl.translate(vertex, fragment, glslHeader)
            if #packed > 0 then
                core.log("shader arrays as vectors of four (Adreno misreads arrays of ints): " ..
                         table.concat(packed, ", ") .. " in " .. shaderLabel(s.fragment))
            end
            if #dropped > 0 then
                -- uniform initializers ES can't take and glsl.lua can't work out
                core.warn("shader uniforms start at 0 here (their initializers aren't plain numbers): " ..
                          table.concat(dropped, ", ") .. " in " .. shaderLabel(s.fragment))
            end
            if #conversions.failed > 0 then
                -- GPUs without implicit int -> float conversions may not take it
                core.log("shader types not followed (" .. table.concat(conversions.failed, "; ") ..
                         "): " .. shaderLabel(s.fragment))
            end
            ok, err = xtech_gfx_shaderCompile(key, vs, fs, inits)
            if not ok and conversions.count > 0 then
                -- glsltypes.lua got something wrong: the translation without it
                -- still compiles where the GPU converts by itself (the Odin)
                local vs2, fs2, inits2 = core.glsl.translate(vertex, fragment, glslHeader, { conversions = false })
                local ok2 = xtech_gfx_shaderCompile(key, vs2, fs2, inits2)
                if ok2 then
                    core.warn("shader compiles only without glsltypes.lua's conversions: " ..
                              shaderLabel(s.fragment) .. "\n" .. tostring(err))
                    ok, err, vs, fs, inits = true, nil, vs2, fs2, inits2
                end
            end
            cacheSet(cacheKey, vs .. "\0" .. fs .. "\0" .. inits)
        end
    end

    if ok then
        s.uniforms = engineVariables(key, false)
        s.attributes = engineVariables(key, true)
        local label = shaderLabel(s.fragment)
        if overLimitLabels[label] then
            core.warn("shader fits this GPU with " .. sizeDefines(s.fragment) .. ": " .. label)
        end
    elseif string.find(tostring(err), "[Ll]imit") or string.find(tostring(err), "exceeded") or
           string.find(tostring(err), "cannot find a suitable location") then
        -- Over this GPU's limits (SMATRS's map terrain asks for more uniforms than
        -- macOS allows; Adreno says its "Uniform variants cannot find a suitable
        -- location/component"). Report it uncompiled with no variables, as a GPU
        -- that can't take it does, so scripts with smaller fallbacks try those.
        local label = shaderLabel(s.fragment)
        overLimitLabels[label] = true
        local sizes = sizeDefines(s.fragment)
        core.warn("shader over this GPU's limits (scripts may retry smaller)" ..
                  (sizes ~= "" and " with " .. sizes or "") .. ": " .. label .. "\n" .. tostring(err))
        s.uniforms, s.attributes, s.overLimit = {}, {}, true
    else
        core.warn("shader didn't compile here (drawn without it): " ..
                  shaderLabel(s.fragment) .. "\n" .. tostring(err))
        s.uniforms, s.attributes = sourceVariables(s.vertex, s.fragment)
    end
    return ok
end

function dll.FFI_ShaderCompile(obj)
    local key = handleKey(obj)
    local s = shaders[key]
    if s == nil then
        return false
    end
    if not s.uniforms then
        compileShader(key)
    end
    return not s.overLimit
end

function dll.FFI_ShaderError(obj)
    return nil
end

-- ffi_graphics reads these with ffi.string, which takes a Lua string as well
function dll.FFI_GetUniformInfo(obj, idx)
    local s = shaders[handleKey(obj)]
    return s and s.uniforms and s.uniforms[tonumber(idx) + 1]
end

function dll.FFI_GetAttributeInfo(obj, idx)
    local s = shaders[handleKey(obj)]
    return s and s.attributes and s.attributes[tonumber(idx) + 1]
end

-- Draws without a shader that the engine's own queue can't make (into or from
-- capture buffers, lines) use SMBX2's standard shader. A plain handle number:
-- FFI_ShaderObjRef isn't declared yet while this file loads.
do
    local key = nextHandle
    nextHandle = nextHandle + 1
    shaders[key] = {
        vertex = core.readFile(core.smbxPath .. "/scripts/shaders/standard.vert") or "",
        fragment = core.readFile(core.smbxPath .. "/scripts/shaders/standard.frag") or "",
    }
    if compileShader(key) then
        xtech_gfx_setStandardShader(key)
    end
end

-- Capture buffers: the engine's render targets
-- (nonskippable: drawn into even in frames that aren't drawn, see xtech_lua_draw.h)
function dll.FFI_CaptureBuffer(w, h, nonskippable)
    local handle = newHandle("CaptureBufferRef*")
    nonskippable = nonskippable == true
    if not xtech_gfx_bufferCreate(handleKey(handle), tonumber(w), tonumber(h), nonskippable) then
        core.missingAPI("capture buffers (this renderer has none; draws with them are skipped)")
    end
    return handle
end

function dll.FFI_CaptureBufferFree(buf)
    xtech_gfx_bufferFree(handleKey(buf))
end

function dll.FFI_CaptureBufferCaptureAt(buf, priority)
    xtech_gfx_bufferCapture(handleKey(buf), tonumber(priority))
end

function dll.FFI_CaptureBufferClear(buf, priority)
    xtech_gfx_bufferClear(handleKey(buf), tonumber(priority))
end

-- Graphics.redirectCameraFB: everything drawn to the camera between the two
-- priorities, the engine's objects too, goes into the buffer instead
function dll.FFI_RedirectCameraFB(buf, startPriority, endPriority)
    if buf ~= nil then
        xtech_gfx_redirect(handleKey(buf), tonumber(startPriority), tonumber(endPriority))
    end
end

-- The engine's screen size (SMATRS asks for 960x540)
function dll.FFI_GraphicsSetMainFramebufferSize(w, h)
    xtech_gfx_setFramebufferSize(w, h)
end

function dll.FFI_GraphicsGetMainFramebufferSize()
    return ffi.new("FBSize", xtech_gfx_getFramebufferSize())
end


-------------------
-- ffi_layer.lua --
-------------------

function dll.LunaLuaShowLayer(layerIndex, noSmoke)
    xtech_layer_show(layerIndex, noSmoke and true or false)
end

function dll.LunaLuaHideLayer(layerIndex, noSmoke)
    xtech_layer_hide(layerIndex, noSmoke and true or false)
end


--------------------------
-- ffi_customparams.lua --
--------------------------
-- Per-object settings from the level file, merged over the config pack's
-- defaults (extrasettings.lua). ffi_customparams only indexes these arrays and
-- hands entries to ffi.string, so Lua tables of strings stand in for LunaLua's
-- const char**, with index 0 the first object like theirs. nil = no settings.

local extraSettings = core.extraSettings

-- kind is "npc", "bgo" or "block"; the engine counts from 1
local function objectParams(kind)
    local t = xtech_misc_customParams(kind)
    local ret = {}
    for i, id in ipairs(t.ids) do
        ret[i - 1] = extraSettings.object(kind, id, t.params[i])
    end
    return ret
end

function dll.LunaLuaGetLevelCustomParams()
    return extraSettings.simple("level", xtech_misc_customParams("level"))
end

function dll.LunaLuaGetSectionCustomParams()
    local t = xtech_misc_customParams("section")
    local ret = {}
    for i = 0, 20 do
        ret[i] = extraSettings.simple("section", t[i])
    end
    return ret
end

function dll.LunaLuaGetNpcCustomParams()
    return objectParams("npc")
end

function dll.LunaLuaGetBgoCustomParams()
    return objectParams("bgo")
end

function dll.LunaLuaGetBlockCustomParams()
    return objectParams("block")
end

function dll.LunaLuaGetDefaultLevelCustomParams()
    return extraSettings.simple("level", "{}")
end

function dll.LunaLuaGetDefaultSectionCustomParams()
    return extraSettings.simple("section", "{}")
end

function dll.LunaLuaGetDefaultNpcCustomParams(id)
    return extraSettings.object("npc", id, "{}")
end

function dll.LunaLuaGetDefaultBgoCustomParams(id)
    return extraSettings.object("bgo", id, "{}")
end

function dll.LunaLuaGetDefaultBlockCustomParams(id)
    return extraSettings.object("block", id, "{}")
end


------------------------------------------
-- ffi_player.lua, ffi_npc.lua, ffi_block.lua --
------------------------------------------

-- A script moved a player to another section: onSectionChange follows the
-- current event (boot.lua)
function dll.LunaLuaQueuePlayerSectionChangedEvent(playerIdx)
    core.queueSectionChange(playerIdx)
end

-- Block:collidesWith: which side of the block the player touches (SMBX's
-- FindCollision), from the two objects' mem() addresses
function dll.LunaLuaBlocksTestCollision(plAddr, blAddr)
    return xtech_block_testCollision(tonumber(plAddr), tonumber(blAddr))
end

-- ctrlnotification.lua's battery warning; LunaLua also returns
-- SDL_JOYSTICK_POWER_UNKNOWN (-1) unless battery reporting is turned on
function dll.LunaLuaGetSelectedControllerPowerLevel(playerNum)
    return -1
end
-- LunaLua keeps extra per-object fields beside SMBX's own memory (layouts in
-- its LuaProxyFFI.cpp), indexed like the object arrays. The engine checks them
-- in its collisions, so they live there (SMBX2NPCExt_t etc. in src/globals.h):
-- inside each NPC and block, so they move with it, and in an array for
-- players (1000+ are SMBX2's character templates). For NPCs and blocks the
-- struct spans a whole engine object, with LunaLua's fields where the engine
-- keeps them, so that indexing the array steps from object to object.
local extLayout = __xtech_extendedFields

local NPC_FIELDS = [[
    bool noblockcollision;
    bool nonpccollision;
    short fullyInsideSection;
    unsigned int collisionGroup;]]

local BLOCK_FIELDS = [[
    double layerSpeedX;
    double layerSpeedY;
    double extraSpeedX;
    double extraSpeedY;
    unsigned int collisionGroup;]]

local function objectStruct(name, fields, layout)
    return string.format("typedef struct %s_\n{\n    char _xt_before[%d];\n%s\n    char _xt_after[%d];\n} %s;",
                         name, layout.offset, fields, layout.stride - layout.offset - layout.size, name)
end

-- The engine's struct and ours must agree, or every field lands in the wrong place
local function checkLayout(name, firstField, layout)
    if ffi.sizeof(name) ~= layout.stride or ffi.offsetof(name, firstField) ~= layout.offset then
        error(name .. " doesn't match the engine's layout", 2)
    end
end

function dll.LunaLuaGetPlayerExtendedFieldsStruct()
    return [[
typedef struct ExtendedPlayerFields_
{
    bool noblockcollision;
    bool nonpcinteraction;
    bool noplayerinteraction;
    unsigned int collisionGroup;
    int slidingTimeSinceOnSlope;
} ExtendedPlayerFields;]]
end

function dll.LunaLuaGetNPCextendedFieldsStruct()
    return objectStruct("ExtendedNPCFields", NPC_FIELDS, extLayout.npc)
end

function dll.LunaLuaGetBlockExtendedFieldsStruct()
    return objectStruct("ExtendedBlockFields", BLOCK_FIELDS, extLayout.block)
end

function dll.LunaLuaGetPlayerExtendedFieldsArray()
    return ffi.cast("ExtendedPlayerFields*", extLayout.player)
end
function dll.LunaLuaGetNPCExtendedFieldsArray()
    checkLayout("ExtendedNPCFields", "noblockcollision", extLayout.npc)
    return ffi.cast("ExtendedNPCFields*", extLayout.npc.base)
end
function dll.LunaLuaGetBlockExtendedFieldsArray()
    checkLayout("ExtendedBlockFields", "layerSpeedX", extLayout.block)
    return ffi.cast("ExtendedBlockFields*", extLayout.block.base)
end

-- NPC:transform sends onNPCTransform itself; this keeps the engine from
-- sending it again when the hit or despawn it happened during ends
function dll.LunaLuaMarkNPCTransformationAsHandledByLua(npcIdx, oldID, newID)
    xtech_npc_transformHandled(tonumber(npcIdx), tonumber(oldID), tonumber(newID))
end


-----------------------------------------------------------
-- Collision groups (ffi_misc.lua and the ffi_* objects) --
-----------------------------------------------------------
-- LunaLua's CollisionMatrix (Misc/CollisionMatrix.cpp), with the group-name
-- layer SMBX2 now expects on top. Objects store a group index in their extended
-- fields; index 0 is the unnamed default group. By default two objects collide
-- unless they share a named group; Misc.groupsCollide flips single pairs.
-- An index is freed once no object and no flipped pair refers to it.
-- The engine's collisions read objects' indices and a copy of the flipped
-- pairs (src/main/smbx2_collision.h); this keeps the names.

-- Each level starts with a new Lua state and no groups; so does the engine's copy
xtech_collision_clear()

local groupNames = { [0] = "" } -- index -> name
local groupIndices = { [""] = 0 } -- name -> index
local groupRefs = {}            -- index -> objects + flipped pairs using it
local groupStrings = {}         -- index -> the FFIString handed to scripts
local freeIndices = {}
local nextIndex = 1
local flipped = {}              -- min * PAIR_KEY + max -> true where not default
local flippedCount = 0
local PAIR_KEY = 2^24

local function groupName(name)
    if name == nil then
        return ""
    end
    return tostring(name)
end

-- The index for a name, made on first use (with no references yet)
local function indexFor(name)
    local idx = groupIndices[name]
    if idx then
        return idx
    end
    idx = table.remove(freeIndices) or nextIndex
    if idx == nextIndex then
        nextIndex = nextIndex + 1
    end
    groupNames[idx] = name
    groupIndices[name] = idx
    groupRefs[idx] = 0
    groupStrings[idx] = nil
    return idx
end

local function releaseIfUnused(idx)
    if idx ~= 0 and groupRefs[idx] == 0 then
        groupIndices[groupNames[idx]] = nil
        groupNames[idx] = nil
        groupRefs[idx] = nil
        groupStrings[idx] = nil
        freeIndices[#freeIndices + 1] = idx
    end
end

local function addRef(idx, n)
    if idx ~= 0 and groupRefs[idx] then
        groupRefs[idx] = groupRefs[idx] + n
        releaseIfUnused(idx)
    end
end

local function indicesCollide(i, j)
    if i > j then
        i, j = j, i
    end
    local collide = i == 0 or i ~= j
    if flippedCount > 0 and flipped[i * PAIR_KEY + j] then
        return not collide
    end
    return collide
end

function dll.LunaLuaCollisionMatrixGetGroupIndicesCollide(i, j)
    return indicesCollide(i, j)
end

-- A name nothing uses yet has no flipped pairs and differs from every used group
function dll.LunaLuaCollisionMatrixGetGroupIndexCollidesWithGroup(i, name)
    local j = groupIndices[groupName(name)]
    if j == nil then
        return true
    end
    return indicesCollide(i, j)
end

function dll.LunaLuaCollisionMatrixGetGroupsCollide(a, b)
    a, b = groupName(a), groupName(b)
    local i, j = groupIndices[a], groupIndices[b]
    if i == nil or j == nil then
        return a == "" or b == "" or a ~= b
    end
    return indicesCollide(i, j)
end

function dll.LunaLuaCollisionMatrixSetGroupsCollide(a, b, collide)
    local i, j = indexFor(groupName(a)), indexFor(groupName(b))
    if i > j then
        i, j = j, i
    end
    local key = i * PAIR_KEY + j
    local wantFlip = collide ~= (i == 0 or i ~= j)
    if wantFlip and not flipped[key] then
        flipped[key] = true
        flippedCount = flippedCount + 1
        xtech_collision_setFlipped(i, j, true)
        addRef(i, 1)
        addRef(j, 1)
    elseif not wantFlip and flipped[key] then
        flipped[key] = nil
        flippedCount = flippedCount - 1
        xtech_collision_setFlipped(i, j, false)
        addRef(i, -1)
        addRef(j, -1)
    else
        releaseIfUnused(i)
        releaseIfUnused(j)
    end
end

-- Moves one object from its old group to a new one and returns the new index
function dll.LunaLuaCollisionMatrixAssignGroup(previous, name)
    local idx = indexFor(groupName(name))
    addRef(idx, 1)
    addRef(previous, -1)
    return idx
end

-- Scripts read it as ffi.string(s.buf, s.size), which takes a Lua string as buf
function dll.LunaLuaCollisionMatrixGetGroupFromIndex(idx)
    local s = groupStrings[idx]
    if s == nil then
        local name = groupNames[idx]
        if name == nil then
            return { buf = "", size = 0 }
        end
        s = { buf = name, size = #name }
        groupStrings[idx] = s
    end
    return s
end

-- LunaLua's gRawKeymap[4]: the keys SMBX read for players 1-2 this frame, then
-- last frame's (runtimeHookCheckInput). player.rawKeys reads them, so menus see
-- what was pressed even when scripts change player.keys, or while an event's
-- player controls hold the player (Luigi's Lost Memories' "Press JUMP to wake
-- up!" holds Down and waits for rawKeys.jump). boot.lua calls
-- core.updateRawKeys each time the engine reads input, before onInputUpdate;
-- the keys come from the engine before those controls (xtech_input_rawKeys).
local rawKeymap
local function getRawKeymap()
    rawKeymap = rawKeymap or ffi.new("LunaLuaKeyMap[4]")
    return rawKeymap
end
function dll.LunaLuaGetRawKeymapArray()
    return getRawKeymap()
end

-- LunaLuaKeyMap's fields, in the order of xtech_input_rawKeys' bits
local rawKeyFields = { "up", "down", "left", "right", "jump", "altJump", "run", "altRun", "dropItem", "pause" }
local band, lshift = bit.band, bit.lshift
function core.updateRawKeys()
    local keymap = getRawKeymap()
    for i = 0, 1 do
        keymap[i + 2] = keymap[i]
        local keys = keymap[i]
        local bits = xtech_input_rawKeys(i)
        for k = 1, 10 do
            -- -1 when held, as SMBX's VB6 booleans
            keys[rawKeyFields[k]] = (band(bits, lshift(1, k - 1)) ~= 0) and -1 or 0
        end
    end
end

-- Player(1000 + id): the stored state of a character not in play. These live in
-- the engine's mem() emulation (xtech_mem_get), 0 for IDs it has no room for.
function dll.LunaLuaGetTemplateAddressForCharacter(id)
    return xtech_mem_templateAddress(id)
end

-- Zero-terminated. TheXTech has SMBX 1.3's five characters.
local characterIds
function dll.LunaLuaGetValidCharacterIDArray()
    characterIds = characterIds or ffi.new("short[6]", 1, 2, 3, 4, 5, 0)
    return characterIds
end


return setmetatable(dll, {
    __index = function(t, name)
        local accessor = defineAccessor(name)
        if accessor then
            rawset(t, name, accessor)
            return accessor
        end
        local function notYet()
            core.missingAPI("LunaDll." .. tostring(name) .. "()")
        end
        rawset(t, name, notYet)
        return notYet
    end,
})

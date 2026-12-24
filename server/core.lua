ESX = nil
TriggerEvent('esx:getSharedObject', function(obj) ESX = obj end)
-- ESX Legacy no longer answers that event
if not ESX then ESX = exports['es_extended']:getSharedObject() end

-- The client only says which car it wants or which plate it sells. Prices, plates and owners are decided here.
local Busy = {} -- [source] = true while a purchase or a sale is being processed

local function isNear(src, spot, radius)
    -- Without OneSync the server cannot see where players are. The other checks still apply.
    if GetConvar('onesync', 'off') == 'off' then return true end
    local ped = GetPlayerPed(src)
    return ped ~= 0 and #(GetEntityCoords(ped) - vector3(spot['x'], spot['y'], spot['z'])) <= radius
end

-- The same model can be saved as a positive or a negative number.
local function sameModel(a, b)
    a, b = tonumber(a), tonumber(b)
    return a ~= nil and b ~= nil and a % 4294967296 == b % 4294967296
end

local function plateExists(plate)
    return MySQL.Sync.fetchAll("SELECT plate FROM owned_vehicles WHERE plate = @plate", { ['@plate'] = plate })[1] ~= nil
end

local function hasLicense(identifier)
    return MySQL.Sync.fetchAll("SELECT * FROM user_licenses WHERE owner = @owner AND type = @type",
    {
        ['@owner'] = identifier,
        ['@type'] = Config['VS']['LicenseRequired']
    })[1] ~= nil
end

local function randomPlate()
    local plate
    repeat
        if Config['VS']['RandomPlate'] then
            plate = string.char(math.random(65, 90), math.random(65, 90), math.random(65, 90)) .. " " .. math.random(1000, 9999)
        else
            plate = "NEK " .. math.random(1000, 9999)
        end
    until not plateExists(plate)
    return plate
end

-- Letters, numbers and spaces, 8 at most: what the game can show. Returns nil when it is not valid.
local function cleanPlate(plate)
    if type(plate) ~= 'string' then return nil end
    plate = plate:upper():match('^%s*(.-)%s*$')
    if #plate < 1 or #plate > 8 or plate:find('[^A-Z0-9 ]') then return nil end
    return plate
end

local function sendWB(message)
    if not Config['EnableWebhook'] or Config['Webhook'] == '' then return end
	PerformHttpRequest(Config['Webhook'], function(err, text, headers) end, 'POST', json.encode({
		username = Config['Username'],
		embeds = {{
			["color"] = color,
			["author"] = {
				["name"] = Config['CommunityName'],
				["icon_url"] = Config['CommunityLogo']
			},
			["description"] = "".. message .."",
			["footer"] = {
				["text"] = "• "..os.date("%x %X %p"),
			},
		}}, 
		avatar_url = Config['Avatar']
	}),
	{
		['Content-Type'] = 'application/json'
	})
end

ESX.RegisterServerCallback('nek_vs:checkLicense', function(src, cb)
    local allowed = hasLicense(ESX.GetPlayerFromId(src).identifier)
    if not allowed then
        TriggerClientEvent('esx:showNotification', src, _('notHaveLicense'))
    end
    cb(allowed)
end)

-- Answers whether a personalized plate can be used
ESX.RegisterServerCallback('nek_vs:existPlate', function(source, cb, plate)
    plate = cleanPlate(plate)
    cb(plate ~= nil and not plateExists(plate))
end)

ESX.RegisterServerCallback('nek_vs:isYourCar', function(source, cb, plate)
    local xPlayer = ESX.GetPlayerFromId(source)
    MySQL.Async.fetchAll("SELECT plate FROM owned_vehicles WHERE plate = @plate AND owner = @owner",
    {
        ['@owner'] = xPlayer.identifier,
        ['@plate'] = tostring(plate)
    },
    function(results)
        cb(results[1] ~= nil)
    end)
end)

local function sellVehicle(src, plate)
    local xPlayer = ESX.GetPlayerFromId(src)
    if not xPlayer or type(plate) ~= 'string' then return end

    local atSeller = false
    for _, spot in pairs(Config['VS']['Sellers']['Locations']) do
        atSeller = atSeller or isNear(src, spot, 10.0)
    end
    if not atSeller then return end

    local owner = { ['@owner'] = xPlayer.identifier, ['@plate'] = plate }
    local row = MySQL.Sync.fetchAll("SELECT vehicle FROM owned_vehicles WHERE plate = @plate AND owner = @owner", owner)[1]
    local model = row and json.decode(row.vehicle).model
    local car
    for _, v in pairs(Config['VS']['Cars']) do
        if sameModel(model, GetHashKey(v['model'])) then car = v end
    end
    if not car then return end

    -- The money is given only if this request is the one that removed the car
    if MySQL.Sync.execute("DELETE FROM owned_vehicles WHERE plate = @plate AND owner = @owner", owner) ~= 1 then return end

    local price = math.floor(car['price'] * Config['VS']['Sellers']['Percentage'] / 100 + 0.5)
    xPlayer.addMoney(price)
    TriggerClientEvent('nek_vs:sold', src, price)
    sendWB("**" .. xPlayer.identifier .. "** sold a vehicle\n\n**Price:** $" .. price .. "\n**Model:** " .. car['label'] .. "\n**Plate:** " .. plate)
end

local function buyCar(src, index, mode, wantedPlate)
    local xPlayer = ESX.GetPlayerFromId(src)
    local car = Config['VS']['Cars'][index]
    if not xPlayer or not car or (mode ~= 'bank' and mode ~= 'money') then return end
    if not isNear(src, car, 10.0) then
        TriggerClientEvent('esx:showNotification', src, _('tooFar'))
        return
    end
    if Config['VS']['NeedLicense'] and not hasLicense(xPlayer.identifier) then
        TriggerClientEvent('esx:showNotification', src, _('notHaveLicense'))
        return
    end

    local plate
    if wantedPlate ~= nil and Config['VS']['PersonalizedPlate'] then
        plate = cleanPlate(wantedPlate)
        if not plate or plateExists(plate) then
            TriggerClientEvent('nek_vs:plateRefused', src)
            TriggerClientEvent('esx:showNotification', src, _('plateAlreadyExists'))
            return
        end
    else
        plate = randomPlate()
    end

    -- The database took a moment: the player may have left
    xPlayer = ESX.GetPlayerFromId(src)
    if not xPlayer then return end

    local price = car['price']
    local funds = mode == 'bank' and xPlayer.getAccount('bank').money or mode == 'money' and xPlayer.getMoney()
    if funds < price then
        TriggerClientEvent('esx:showNotification', src, "No tienes dinero suficiente")
        sendWB("**" .. xPlayer.identifier .. "** try to buy with account **" .. mode .. "** with a price of **$" .. price .. "** but doesn't have money.")
        return
    end

    if mode == 'bank' then
        xPlayer.removeAccountMoney('bank', price)
    else
        xPlayer.removeMoney(price)
    end

    local ok, saved = pcall(MySQL.Sync.execute, "INSERT INTO owned_vehicles (owner, plate, vehicle) VALUES (@owner, @plate, @vehicle)",
    {
        ['@owner'] = xPlayer.identifier,
        ['@plate'] = plate,
        ['@vehicle'] = json.encode({ model = GetHashKey(car['model']), plate = plate })
    })
    if not ok or saved ~= 1 then
        -- The car was not saved: give the money back
        if mode == 'bank' then
            xPlayer.addAccountMoney('bank', price)
        else
            xPlayer.addMoney(price)
        end
        print("[^4nek_vehicleshop^7] ^1The car could not be saved: " .. tostring(saved) .. "^7")
        return
    end
    TriggerClientEvent('nek_vs:giveCar', src, car['model'], plate, car['spawner'])
    TriggerClientEvent('esx:showNotification', src, _('getVehicle_1') .. plate .. _('getVehicle_2') .. car['label'])
    sendWB("**" .. xPlayer.identifier .. "** buy a vehicle\n\n**Price:** $" .. price .. "\n**Model:** " .. car['label'] .. "\n**Plate:** " .. plate .. "\n**Account:** " .. mode)
end

-- One operation at a time per player: the database takes a moment to answer
local function oneAtATime(action)
    return function(...)
        local src = source
        if Busy[src] then return end
        Busy[src] = true
        local ok, err = pcall(action, src, ...)
        Busy[src] = nil
        if not ok then print("[^4nek_vehicleshop^7] ^1" .. tostring(err) .. "^7") end
    end
end

RegisterNetEvent('nek_vs:sellVehicle', oneAtATime(sellVehicle))
RegisterNetEvent('nek_vs:buyCar', oneAtATime(buyCar))

AddEventHandler('playerDropped', function()
    Busy[source] = nil
end)

-- VERSION CHECKER DON'T DELETE THIS IF YOU WANT TO RECEIVE NEW UPDATES
local name = "[^4nek_vehicleshop^7]"

local function checkVersion(status, latestVersion)
    -- GitHub may not answer: say it and carry on.
    local newest = status == 200 and tonumber(latestVersion)
    if not newest then
        print(name .. " could not check for updates.")
    elseif Config['Version'] < newest then
        print(name .. " ^1is outdated.\nCurrent version: ^8" .. Config['Version'] .. "\nNewest version: ^2" .. newest .. "\n^3Update^7: https://github.com/TtvNekix/nek_vehicleshop")
    else
        print(name .. " is updated.")
    end
end

AddEventHandler('onResourceStart', function(resourceName)
    if GetCurrentResourceName() ~= resourceName then return end
    Wait(2000)
    PerformHttpRequest("https://raw.githubusercontent.com/TtvNekix/vschecker/main/version", checkVersion, "GET")
end)

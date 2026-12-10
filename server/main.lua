local config = require 'config'

local GLOBAL_BUCKET = 0
local HIDDEN_BUCKET = 1

local LOCKDOWN_MODES = {
    inactive = true,
    relaxed = true,
    strict = true,
    no_dummy = true,
    full = true,
}

local nextBucketId = 2

local LEGACY_ROUTING_KEYS = { 'currentBucket', 'oldBucket', 'currentBucketName' }

local buckets = {}
local bucketNames = {}
local clusters = {}
local routingPlayers = {}
local publishEpoch = {}

local addPlayerToBucket

local function isLockdownMode(mode)
    return type(mode) == 'string' and LOCKDOWN_MODES[mode] == true
end

local function readRouting(playerState)
    local routing = playerState.routing
    if type(routing) ~= 'table' then return end
    return routing
end

local function clearLegacyRoutingState(playerState)
    for i = 1, #LEGACY_ROUTING_KEYS do
        local key = LEGACY_ROUTING_KEYS[i]
        if playerState[key] ~= nil then
            playerState:set(key, nil, true)
        end
    end
end

local function publishBucketState(playerState, bucket, previousBucket)
    bucket = tonumber(bucket)
    previousBucket = tonumber(previousBucket)
    if bucket == nil then return end

    playerState:set('routing', {
        bucket = bucket,
        previous = previousBucket,
        name = bucketNames[bucket],
    }, true)

    clearLegacyRoutingState(playerState)
end

local function nextPublishEpoch(playerId)
    local epoch = (publishEpoch[playerId] or 0) + 1
    publishEpoch[playerId] = epoch
    return epoch
end

local function publishTracked(playerId, playerState, bucket, previousBucket)
    nextPublishEpoch(playerId)
    publishBucketState(playerState, bucket, previousBucket)
end

local function resolveBucketId(bucket)
    if type(bucket) == 'string' then
        if bucket == '' then return end
        return buckets[bucket]
    end

    bucket = tonumber(bucket)
    if bucket == nil or bucket < 0 then return end
    return bucket
end

local function applyBucketRules(bucketId, population, lockdown)
    if type(population) == 'boolean' then
        SetRoutingBucketPopulationEnabled(bucketId, population)
    end

    if lockdown ~= nil then
        SetRoutingBucketEntityLockdownMode(bucketId, lockdown)
    end
end

local function getPlayerIdFromPed(ped)
    local players = GetPlayers()
    for i = 1, #players do
        local playerId = tonumber(players[i])
        if playerId and GetPlayerPed(playerId) == ped then
            return playerId
        end
    end
end

local function movePlayerEntities(playerId, bucket)
    local ped = GetPlayerPed(playerId)
    if not ped or ped == 0 or not DoesEntityExist(ped) then return end

    local vehicle = GetVehiclePedIsIn(ped, false)
    if vehicle ~= 0 and DoesEntityExist(vehicle) then
        SetEntityRoutingBucket(vehicle, bucket)

        for seat = -1, 30 do
            local occupant = GetPedInVehicleSeat(vehicle, seat)
            if occupant ~= 0 and occupant ~= ped and DoesEntityExist(occupant) then
                local occupantId = getPlayerIdFromPed(occupant)
                if occupantId then
                    addPlayerToBucket(occupantId, bucket, true)
                else
                    SetEntityRoutingBucket(occupant, bucket)
                end
            end
        end
    end

    local objects = GetAllObjects()
    for i = 1, #objects do
        local object = objects[i]
        if DoesEntityExist(object) and GetEntityAttachedTo(object) == ped then
            SetEntityRoutingBucket(object, bucket)
        end
    end
end

---@param playerId number
---@return { currentBucket: number|nil, oldBucket: number|nil, bucket: number } | nil
local function getPlayerBucket(playerId)
    playerId = tonumber(playerId)
    if not playerId then return end

    local player = Player(playerId)
    if not player or not player.state then return end

    local routing = readRouting(player.state)
    local currentBucket
    local oldBucket
    if routing then
        currentBucket = tonumber(routing.bucket)
        oldBucket = tonumber(routing.previous)
    end

    return {
        currentBucket = currentBucket,
        oldBucket = oldBucket,
        bucket = GetPlayerRoutingBucket(playerId),
    }
end

---@param playerId number
---@param bucket number
---@param force? boolean
---@return boolean
function addPlayerToBucket(playerId, bucket, force)
    playerId = tonumber(playerId)
    bucket = tonumber(bucket)
    if not playerId or bucket == nil or bucket < 0 then return false end

    if routingPlayers[playerId] then
        return GetPlayerRoutingBucket(playerId) == bucket
    end

    local player = Player(playerId)
    if not player or not player.state then return false end

    local playerState = player.state
    local liveBucket = GetPlayerRoutingBucket(playerId)

    if liveBucket == bucket and not force then
        local routing = readRouting(playerState)
        local published
        if routing then
            published = tonumber(routing.bucket)
        end

        if published ~= bucket then
            local previousBucket = liveBucket
            if routing and routing.previous ~= nil then
                previousBucket = tonumber(routing.previous)
            end

            publishTracked(playerId, playerState, liveBucket, previousBucket)
        end

        return true
    end

    routingPlayers[playerId] = true

    SetPlayerRoutingBucket(playerId, bucket)
    movePlayerEntities(playerId, bucket)

    local applied = GetPlayerRoutingBucket(playerId)
    publishTracked(playerId, playerState, applied, liveBucket)
    routingPlayers[playerId] = nil
    return applied == bucket
end

---@param playerId number
---@return boolean
local function routePlayerToHiddenBucket(playerId)
    return addPlayerToBucket(playerId, HIDDEN_BUCKET, true)
end

---@param playerId number
---@return boolean
local function routePlayerToGlobalBucket(playerId)
    return addPlayerToBucket(playerId, GLOBAL_BUCKET, true)
end

---@param name string
---@param population? boolean
---@param lockdown? string
---@return number | nil
local function createBucketId(name, population, lockdown)
    if type(name) ~= 'string' or name == '' then return end
    if lockdown ~= nil and not isLockdownMode(lockdown) then return end

    local existing = buckets[name]
    if existing then return existing end

    if type(population) ~= 'boolean' then
        population = false
    end

    local bucketId = nextBucketId
    nextBucketId += 1
    buckets[name] = bucketId
    bucketNames[bucketId] = name
    applyBucketRules(bucketId, population, lockdown)
    return bucketId
end

---@param name string
---@param population? boolean
---@param lockdown? string
---@return number | nil
local function requestBucketId(name, population, lockdown)
    if type(name) ~= 'string' or name == '' then return end
    if lockdown ~= nil and not isLockdownMode(lockdown) then return end
    return buckets[name] or createBucketId(name, population, lockdown)
end

---@param bucket number | string
---@param options { population?: boolean, lockdown?: string }
---@return boolean
local function setBucketOptions(bucket, options)
    if type(options) ~= 'table' then return false end

    local bucketId = resolveBucketId(bucket)
    if bucketId == nil then return false end

    local hasPopulation = type(options.population) == 'boolean'
    local hasLockdown = options.lockdown ~= nil
    if not hasPopulation and not hasLockdown then return false end
    if hasLockdown and not isLockdownMode(options.lockdown) then return false end

    local population = nil
    if hasPopulation then
        population = options.population
    end

    local lockdown = nil
    if hasLockdown then
        lockdown = options.lockdown
    end

    applyBucketRules(bucketId, population, lockdown)
    return true
end

---@param name string
---@return number | nil
local function getBucketId(name)
    if type(name) ~= 'string' then return end
    return buckets[name]
end

---@param bucketId number
---@return string | nil
local function getBucketName(bucketId)
    bucketId = tonumber(bucketId)
    if bucketId == nil then return end
    return bucketNames[bucketId]
end

---@param bucket number | string
---@return number[] | nil
local function getPlayersInBucket(bucket)
    local bucketId = resolveBucketId(bucket)
    if bucketId == nil then return end

    local players = GetPlayers()
    local occupants = {}
    local count = 0

    for i = 1, #players do 
        local playerId = tonumber(players[i])
        if playerId and GetPlayerRoutingBucket(playerId) == bucketId then
            count += 1
            occupants[count] = playerId
        end
    end

    return occupants
end

---@param eventName string
---@param playerIds number[] | nil
---@return boolean
local function triggerClientEventForPlayers(eventName, playerIds, ...)
    if type(eventName) ~= 'string' or eventName == '' then return false end
    if not playerIds then return false end

    lib.triggerClientEvent(eventName, playerIds, ...)
    return true
end

---@param eventName string
---@param bucket number | string
---@return boolean
local function triggerClientEventForBucket(eventName, bucket, ...)
    if type(eventName) ~= 'string' or eventName == '' then return false end
    return triggerClientEventForPlayers(eventName, getPlayersInBucket(bucket), ...)
end

---@param name string
---@return boolean
local function createCluster(name)
    if type(name) ~= 'string' or name == '' then return false end
    if clusters[name] then return true end

    clusters[name] = {
        buckets = {},
        index = {},
    }

    return true
end

---@param name string
---@return boolean
local function removeCluster(name)
    if type(name) ~= 'string' or not clusters[name] then return false end

    clusters[name] = nil
    return true
end

---@param cluster string
---@param bucket number | string
---@return boolean
local function addBucketToCluster(cluster, bucket)
    if type(cluster) ~= 'string' then return false end

    local group = clusters[cluster]
    if not group then return false end

    local bucketId = resolveBucketId(bucket)
    if bucketId == nil then return false end
    if group.index[bucketId] then return true end

    local count = #group.buckets + 1
    group.buckets[count] = bucketId
    group.index[bucketId] = count
    return true
end

---@param cluster string
---@param bucket number | string
---@return boolean
local function removeBucketFromCluster(cluster, bucket)
    if type(cluster) ~= 'string' then return false end

    local group = clusters[cluster]
    if not group then return false end

    local bucketId = resolveBucketId(bucket)
    if bucketId == nil then return false end

    local index = group.index[bucketId]
    if not index then return false end

    local count = #group.buckets
    for i = index, count - 1 do
        local nextBucketId = group.buckets[i + 1]
        group.buckets[i] = nextBucketId
        group.index[nextBucketId] = i
    end

    group.buckets[count] = nil
    group.index[bucketId] = nil
    return true
end

---@param cluster string
---@return number[] | nil
local function getClusterBuckets(cluster)
    if type(cluster) ~= 'string' then return end

    local group = clusters[cluster]
    if not group then return end

    local sourceBuckets = group.buckets
    local list = {}
    for i = 1, #sourceBuckets do
        list[i] = sourceBuckets[i]
    end

    return list
end

---@param cluster string
---@return number[] | nil
local function getPlayersInCluster(cluster)
    if type(cluster) ~= 'string' then return end

    local group = clusters[cluster]
    if not group then return end

    local bucketIndex = group.index
    local players = GetPlayers()
    local occupants = {}
    local count = 0

    for i = 1, #players do
        local playerId = tonumber(players[i])
        if playerId and bucketIndex[GetPlayerRoutingBucket(playerId)] then
            count += 1
            occupants[count] = playerId
        end
    end

    return occupants
end

---@param eventName string
---@param cluster string
---@return boolean
local function triggerClientEventForCluster(eventName, cluster, ...)
    if type(eventName) ~= 'string' or eventName == '' then return false end
    return triggerClientEventForPlayers(eventName, getPlayersInCluster(cluster), ...)
end

local function clearBucketNameState(bucketId)
    local players = GetPlayers()
    for i = 1, #players do
        local playerId = tonumber(players[i])
        local player = playerId and Player(playerId)
        local routing = player and player.state and readRouting(player.state)
        local published = routing and tonumber(routing.bucket)
        if published == bucketId and routing.name ~= nil then
            player.state:set('routing', {
                bucket = published,
                previous = tonumber(routing.previous),
            }, true)
        end
    end
end

---@param name string
---@return boolean
local function removeBucketId(name)
    if type(name) ~= 'string' then return false end

    local bucketId = buckets[name]
    if not bucketId then return false end

    buckets[name] = nil
    bucketNames[bucketId] = nil
    clearBucketNameState(bucketId)
    return true
end

---@param entityId number
---@param bucket number | string
---@return boolean
local function moveEntityToBucket(entityId, bucket)
    if not entityId or not DoesEntityExist(entityId) then return false end

    local bucketId = resolveBucketId(bucket)
    if bucketId == nil then return false end

    SetEntityRoutingBucket(entityId, bucketId)
    return GetEntityRoutingBucket(entityId) == bucketId
end

---@param entityId number
---@return boolean
local function moveEntityToGlobalBucket(entityId)
    return moveEntityToBucket(entityId, GLOBAL_BUCKET)
end

local function initPlayerBucket(playerId)
    playerId = tonumber(playerId)
    if not playerId or playerId <= 0 then return end

    local player = Player(playerId)
    if not player or not player.state then return end

    local routing = readRouting(player.state)
    if routing and tonumber(routing.bucket) ~= nil then return end

    local liveBucket = GetPlayerRoutingBucket(playerId)
    publishTracked(playerId, player.state, liveBucket, liveBucket)
end

local function initJoiningPlayer()
    local playerId = source

    SetTimeout(0, function()
        initPlayerBucket(playerId)
    end)
end

local function resetOnlinePlayers()
    local players = GetPlayers()
    for i = 1, #players do
        local playerId = tonumber(players[i])
        local player = playerId and Player(playerId)
        if player and player.state then
            routingPlayers[playerId] = true
            SetPlayerRoutingBucket(playerId, GLOBAL_BUCKET)
            movePlayerEntities(playerId, GLOBAL_BUCKET)
            publishTracked(playerId, player.state, GLOBAL_BUCKET, GLOBAL_BUCKET)
            routingPlayers[playerId] = nil
        end
    end
end

local function onResourceStart(resourceName)
    if resourceName ~= GetCurrentResourceName() then return end
    SetTimeout(0, resetOnlinePlayers)
end

local function onQbPlayerLoaded(player)
    local playerId = player and player.PlayerData and player.PlayerData.source
    if not playerId then return end
    initPlayerBucket(playerId)
end

local function onPlayerBucketChanged(playerId, bucket, oldBucket)
    playerId = tonumber(playerId)
    bucket = tonumber(bucket)
    oldBucket = tonumber(oldBucket)
    if not playerId or bucket == nil then return end
    if routingPlayers[playerId] then return end

    local epoch = nextPublishEpoch(playerId)

    SetTimeout(0, function()
        if publishEpoch[playerId] ~= epoch then return end

        local player = Player(playerId)
        if not player or not player.state then return end
        publishBucketState(player.state, bucket, oldBucket)
    end)
end

local function tell(playerId, description)
    lib.print.info(description)
    lib.notify(playerId, {
        title = 'Routing',
        description = description,
        type = 'inform',
    })
end

local function formatRouting(playerId)
    local player = Player(playerId)
    local routing = player and player.state and readRouting(player.state)
    if not routing then return 'routing missing' end

    return ('bucket %s, previous %s, name %s'):format(
        tostring(routing.bucket),
        tostring(routing.previous),
        tostring(routing.name)
    )
end

local function setRouteCommand(playerId, args)
    if playerId == 0 then return end

    local name = args[1]
    if name and name ~= '' then
        local bucketId = requestBucketId(name, false)
        if not bucketId then return end
        addPlayerToBucket(playerId, bucketId, true)
    else
        routePlayerToGlobalBucket(playerId)
    end

    tell(playerId, formatRouting(playerId))
end

local function routeTestCommand(playerId, args)
    if playerId == 0 then return end

    local action = args[1]
    if action == 'setup' then
        local created = createCluster('hotel')
        local lobby = requestBucketId('hotel_lobby', false)
        local floor = requestBucketId('hotel_floor_2', false)
        local lobbyAdded = addBucketToCluster('hotel', 'hotel_lobby')
        local floorAdded = addBucketToCluster('hotel', 'hotel_floor_2')
        tell(playerId, ('cluster %s, lobby %s, floor %s, added %s %s'):format(
            tostring(created),
            tostring(lobby),
            tostring(floor),
            tostring(lobbyAdded),
            tostring(floorAdded)
        ))
        return
    end

    if action == 'players' then
        local ids = getPlayersInCluster('hotel')
        if not ids then
            tell(playerId, 'cluster missing')
            return
        end
        tell(playerId, ('players %s'):format(json.encode(ids)))
        return
    end

    if action == 'ping' then
        local sent = triggerClientEventForCluster('ox_lib:notify', 'hotel', {
            title = 'Routing',
            description = 'cluster ping',
            type = 'inform',
        })
        tell(playerId, ('ping %s'):format(tostring(sent)))
        return
    end

    if action == 'lockdown' then
        local bad = requestBucketId('route_bad', false, 'nope')
        local openId = requestBucketId('route_open', false)
        local strictId = requestBucketId('route_strict', false, 'strict')
        if openId then
            addPlayerToBucket(playerId, openId, true)
        end
        tell(playerId, ('bad %s, open %s, strict %s'):format(
            tostring(bad),
            tostring(openId),
            tostring(strictId)
        ))
        return
    end

    if action == 'forget' then
        local lobbyId = getBucketId('hotel_lobby')
        if not lobbyId then
            tell(playerId, 'hotel_lobby is not registered')
            return
        end

        local stayed = {}
        local players = GetPlayers()
        for i = 1, #players do
            local id = tonumber(players[i])
            if id and GetPlayerRoutingBucket(id) == lobbyId then
                stayed[#stayed + 1] = id
            end
        end

        local removed = removeBucketId('hotel_lobby')
        local nameGone = getBucketId('hotel_lobby') == nil
        local stillThere = true
        for i = 1, #stayed do
            if GetPlayerRoutingBucket(stayed[i]) ~= lobbyId then
                stillThere = false
            end
        end

        local removedByName = removeBucketFromCluster('hotel', 'hotel_lobby')
        local removedById = removeBucketFromCluster('hotel', lobbyId)
        tell(playerId, ('removed %s, name gone %s, stayed %s in %s, by name %s, by id %s'):format(
            tostring(removed),
            tostring(nameGone),
            tostring(stillThere),
            tostring(lobbyId),
            tostring(removedByName),
            tostring(removedById)
        ))
        return
    end

    tell(playerId, 'use setup, players, ping, forget, or lockdown')
end

SetRoutingBucketPopulationEnabled(HIDDEN_BUCKET, false)

AddEventHandler('onResourceStart', onResourceStart)
AddEventHandler('playerJoining', initJoiningPlayer)
AddEventHandler('ox:playerLoaded', initPlayerBucket)
AddEventHandler('esx:playerLoaded', initPlayerBucket)
AddEventHandler('QBCore:Server:PlayerLoaded', onQbPlayerLoaded)
AddEventHandler('onPlayerBucketChange', onPlayerBucketChanged)

exports('getPlayerBucket', getPlayerBucket)
exports('addPlayerToBucket', addPlayerToBucket)
exports('routePlayerToHiddenBucket', routePlayerToHiddenBucket)
exports('routePlayerToGlobalBucket', routePlayerToGlobalBucket)
exports('createBucketId', createBucketId)
exports('requestBucketId', requestBucketId)
exports('setBucketOptions', setBucketOptions)
exports('getBucketId', getBucketId)
exports('getBucketName', getBucketName)
exports('getPlayersInBucket', getPlayersInBucket)
exports('triggerClientEventForBucket', triggerClientEventForBucket)
exports('createCluster', createCluster)
exports('removeCluster', removeCluster)
exports('addBucketToCluster', addBucketToCluster)
exports('removeBucketFromCluster', removeBucketFromCluster)
exports('getClusterBuckets', getClusterBuckets)
exports('getPlayersInCluster', getPlayersInCluster)
exports('triggerClientEventForCluster', triggerClientEventForCluster)
exports('removeBucketId', removeBucketId)
exports('moveEntityToBucket', moveEntityToBucket)
exports('moveEntityToGlobalBucket', moveEntityToGlobalBucket)

if config.debug then
    RegisterCommand('setroute', setRouteCommand, true)
    RegisterCommand('routetest', routeTestCommand, true)
end

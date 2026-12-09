local BaseUtil = require("ffi/util")
local LuaSettings = require("luasettings")
local http = require("socket.http")
local ltn12 = require("ltn12")
local https = require("ssl.https")
local JSON = require("json")
local lfs = require("libs/libkoreader-lfs")
local DocSettings = require("docsettings")
local sha2 = require("ffi/sha2")

-- Functions expect config parameter, a lua table with the following keys:
-- zotero_dir: Path to a directory where cache files will be stored
-- api_key: self-explanatory
--
-- Directory layout of zoteroapi
-- /items.json: Contains all items
-- /storage/<KEY>/filename.pdf: Actual PDF files
-- /storage/<KEY>/version: Version number of downloaded attachment
-- /meta.lua: Metadata containing library version, items etc.

local API = {}

local SUPPORTED_MEDIA_TYPES = {
    [1] = "application/pdf",
    [2] = "application/epub+zip"
}

local function joinTables(target, source)
    return table.move(source, 1, #source, #target + 1, target)
end

local function file_exists(path)
    if path == nil then return nil end
    return lfs.attributes(path) ~= nil
end

local function table_contains(t, search_value)
    for k, v in pairs(t) do
        if v == search_value then
            return true
        end
    end

    return false
end

local function file_slurp(path)
    if not file_exists(path) then
        return nil
    end
    local f = io.open(path, "r")

    if f == nil then
        return nil
    end

    local content = f:read("*all")
    f:close()
    return content
end

-- Escape all Lua pattern magic characters so the string matches literally.
local function escape_pattern(s)
    return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

-- Quote a string for safe use as a single POSIX shell argument.
local function shell_quote(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- Zotero keys are 8 characters from [A-Z0-9]. Anything else must not end up
-- in a file path or shell command.
local function is_valid_key(key)
    return type(key) == "string" and key:match("^[%w]+$") ~= nil
end

-- Reject file names that could escape the storage directory.
local function is_safe_filename(name)
    return type(name) == "string"
        and name ~= ""
        and name ~= "."
        and name ~= ".."
        and not name:find("[/\\%z]")
end

-- os.execute returns true/nil on Lua 5.2+, but a numeric exit status on
-- Lua 5.1/LuaJIT (which KOReader uses). Normalize to a boolean.
local function execute_succeeded(...)
    local first = ...
    if type(first) == "number" then
        return first == 0
    end
    return first == true
end

-- Remove a file if it exists, ignoring errors.
local function remove_quietly(path)
    if path ~= nil and file_exists(path) then
        os.remove(path)
    end
end

-- Close a file handle unless the ltn12 sink already closed it.
local function close_quietly(f)
    if f ~= nil and io.type(f) == "file" then
        f:close()
    end
end

API._escape_pattern = escape_pattern
API._is_safe_filename = is_safe_filename
API._execute_succeeded = execute_succeeded

function API.cutDecimalPlaces(x, num_places)
    local fac = 10^num_places
    return math.floor(x * fac) / fac
end

function API.init(zotero_dir)
    print("Z: initializing API")
    API.zotero_dir = zotero_dir
    local settings_path = BaseUtil.joinPath(API.zotero_dir, "meta.lua")
    print(settings_path)
    API.settings = LuaSettings:open(settings_path)
    print("Z: settings opened")

    API.storage_dir = BaseUtil.joinPath(API.zotero_dir, "storage")
    if not file_exists(API.storage_dir) then
        lfs.mkdir(API.storage_dir)
    end

    print("Z: storage dir" .. API.storage_dir)
end

function API.getAPIKey()
    return API.settings:readSetting("api_key")
end
function API.setAPIKey(api_key)
    API.settings:saveSetting("api_key", api_key)
end

function API.getUserID()
    return API.settings:readSetting("user_id")
end

function API.setUserID(user_id)
    API.settings:saveSetting("user_id", user_id)
end

function API.getWebDAVEnabled()
    return API.settings:isTrue("webdav_enabled")
end
function API.getWebDAVUser()
    return API.settings:readSetting("webdav_user")
end

function API.getWebDAVPassword()
    return API.settings:readSetting("webdav_password")
end

function API.getWebDAVUrl()
    return API.settings:readSetting("webdav_url")
end

function API.toggleWebDAVEnabled()
    API.settings:toggle("webdav_enabled")
end

function API.setWebDAVUser(user)
    API.settings:saveSetting("webdav_user", user)
end

function API.setWebDAVPassword(password)
    API.settings:saveSetting("webdav_password", password)
end

function API.setWebDAVUrl(url)
    API.settings:saveSetting("webdav_url", url)
end

function API.getLibraryVersion()
    return API.settings:readSetting("library_version_nr", "0")
end

function API.setLibraryVersion(version)
    return API.settings:saveSetting("library_version_nr", version)
end

-- Retrieve underlying settings object to make changes from the outside
function API.getSettings()
    return API.settings
end


-- Check that a webdav connection works by performing a PROPFIND operation on the
-- URL with the associated credentials.
-- returns nil if no problems where found, otherwise error string
function API.checkWebDAV()
    local url = API.getWebDAVUrl()
    if url == nil then
        return "No WebDAV URL provided"
    end

    local user = API.getWebDAVUser()
    local pass = API.getWebDAVPassword()
    local headers = API.getWebDAVHeaders()

    local b, c, h = http.request {
        url = url,
        method = "PROPFIND",
        headers = headers
    }

    if b == nil then
        -- On network errors, the second return value is the error message
        return "Could not reach server: " .. tostring(c)
    elseif c == 200 or c == 207 then
        return nil
    elseif c == 400 or c == 401 or c == 403 then
        return "Reached server, but access forbidden. Check username and password."
    elseif c == 404 then
        return "Server responded with 404 Not Found. Check the URL."
    end

    return "Server responded with unexpected status code " .. tostring(c)
end

-- List of zotero items that need to be synced to the server.  Items that are
-- modified will have a "key" property, new items will not carry this property.
function API.getModifiedItems()
    if API.modified_items == nil then
        API.modified_items = API.settings:readSetting("modified_items", {})
    end

    return API.modified_items
end


-- This just syncs them to disk, it will not modify the Zotero collection!
function API.saveModifiedItems()
    API.settings:flush()
end

function API.getFilterTag()
    return API.settings:readSetting("filter_tag", "")
end

function API.setFilterTag(tag)
    return API.settings:saveSetting("filter_tag", tag)
end

function API.setItems(items)
    API.items = items
    local f = assert(io.open(BaseUtil.joinPath(API.zotero_dir, "items.json"), "w"))
    local content = JSON.encode(API.items)
    f:write(content)
    f:close()
end

function API.getItems()
    if API.items == nil then
        local path = BaseUtil.joinPath(API.zotero_dir, "items.json")
        local file_exists = lfs.attributes(path)

        if not file_exists then
            API.items = {}
        else
            API.items = JSON.decode(file_slurp(path))
        end
    end

    return API.items
end

function API.getCollections()
    if API.collections == nil then
        local path = BaseUtil.joinPath(API.zotero_dir, "collections.json")
        local file_exists = lfs.attributes(path)

        if not file_exists then
            API.collections = {}
        else
            API.collections = JSON.decode(file_slurp(path))
        end
    end

    return API.collections
end

function API.setCollections(collections)
    API.collections = collections
    local f = assert(io.open(BaseUtil.joinPath(API.zotero_dir, "collections.json"), "w"))
    local content = JSON.encode(API.collections)
    f:write(content)
    f:close()
end

function API.verifyResponse(r, c)
    if r ~= 1 then
        return ("Error: " .. tostring(c))
    elseif c ~= 200 then
        return ("Error: API responded with status code " .. c)
    end

    return nil
end

function API.fetchCollectionSize(collection_url, headers)
    print("Determining size of '" .. collection_url .. "'")
    local r, c, h = http.request {
        method = "HEAD",
        url = collection_url,
        headers = headers
    }

    local e = API.verifyResponse(r, c)
    if e ~= nil then return nil, e end

    local total_results = tonumber(h["total-results"])
    if total_results == nil or total_results < 0 then
        return nil, "Error: could not determine number of items in library"
    end

    return tonumber(total_results)
end

-- Fetches a paginated URL collection.
--
-- If no callback is given, it returns an array containing all entries of the collection.
--
-- If a callback is given, it will be called with the entries on each page as they are fetched
-- and the function will return the version number.
--
-- If an error occurs, the function will return nil and the error message as second parameter.
function API.fetchCollectionPaginated(collection_url, headers, callback)
    -- Try to determine the size
    local collection_size, e = API.fetchCollectionSize(collection_url, headers)
    if e ~= nil then return nil, e end

    print(("Fetching %s items."):format(collection_size))
    -- The API returns the results in pages with 100 entries each, loop accordingly.
    local items = {}
    local library_version = 0
    local step_size = 100
    for item_nr = 0, collection_size, step_size do
        local page_url = ("%s&limit=%i&start=%i"):format(collection_url, step_size, item_nr)
        print("Fetching page ", item_nr, page_url)

        local page_data = {}
        local r, c, h = http.request {
            method = "GET",
            url = page_url,
            headers = headers,
            sink = ltn12.sink.table(page_data)
        }

        local e = API.verifyResponse(r, c)
        if e ~= nil then return nil, e end

        library_version = h["last-modified-version"]

        local content = table.concat(page_data, "")
        local ok, result = pcall(JSON.decode, content)
        if not ok then
            return nil, "Error: failed to parse JSON in response"
        end

        if callback then
            callback(result)
        else
            -- add items to the list we return in the end
            table.move(result, 1, #result, #items + 1, items)
        end
    end

    if callback then
        return library_version, nil
    else
        return items, nil
    end

end

function API.ensureKeyAndID()
    local user_id = API.settings:readSetting("user_id", "")
    local api_key = API.settings:readSetting("api_key", "")

    if user_id == "" then
        return "Error: must set User ID"
    elseif api_key == "" then
        return "Error: must set API Key"
    end

    return nil, api_key, user_id
end

function API.getHeaders(api_key)
    return {
        ["zotero-api-key"] = api_key,
        ["zotero-api-version"] = "3"
    }
end

-- Fetch the keys of objects that were permanently deleted (not just moved to
-- the trash) since the given library version.
-- Returns a table with (among others) "items" and "collections" arrays, or
-- nil and an error message.
function API.fetchDeleted(user_id, since, headers)
    local url = ("https://api.zotero.org/users/%s/deleted?since=%s"):format(user_id, since)
    local body = {}
    local r, c = http.request {
        method = "GET",
        url = url,
        headers = headers,
        sink = ltn12.sink.table(body)
    }

    local e = API.verifyResponse(r, c)
    if e ~= nil then return nil, e end

    local ok, result = pcall(JSON.decode, table.concat(body, ""))
    if not ok or type(result) ~= "table" then
        return nil, "Error: failed to parse JSON in response"
    end

    return result, nil
end

function API.syncAllItems()
    local since = API.getLibraryVersion()

    local e, api_key, user_id = API.ensureKeyAndID()
    if e ~= nil then return e end

    local headers = API.getHeaders(api_key)
    local items_url = ("https://api.zotero.org/users/%s/items?since=%s&includeTrashed=true"):format(user_id, since)
    local collections_url = ("https://api.zotero.org/users/%s/collections?since=%s&includeTrashed=true"):format(user_id, since)

    local items = API.getItems()
    local collections = API.getCollections()

    -- Remove objects that were permanently deleted on the server. This is only
    -- needed for incremental syncs, a full sync starts from an empty cache.
    if (tonumber(since) or 0) > 0 then
        local deleted, e = API.fetchDeleted(user_id, since, headers)
        if e ~= nil then return e end
        for _, key in ipairs(deleted.items or {}) do
            items[key] = nil
        end
        for _, key in ipairs(deleted.collections or {}) do
            collections[key] = nil
        end
    end

    -- Sync library items
    local r, e = API.fetchCollectionPaginated(items_url, headers, function(partial_entries)
        print("Received callback, processing entries: " .. #partial_entries)
        for i = 1, #partial_entries do
            -- Ruthlessly update our local items
            local item = partial_entries[i]
            local key = item.key

            -- Check if item was deleted.
            -- Server either sets deleted to true or 1, so we need to check for both
            if item.data ~= nil and (item.data.deleted == 1 or item.data.deleted == true) then
                items[key] = nil
            else
                items[key] = item
            end
        end
    end)
    if e ~= nil then return e end
    API.setItems(items)

    -- Sync library collections
    local r, e = API.fetchCollectionPaginated(collections_url, headers, function(partial_entries)
        print("Received callback, processing entries: " .. #partial_entries)
        for i = 1, #partial_entries do
            -- Ruthlessly update our local items
            local collection = partial_entries[i]
            local key = collection.key
            if collection.data ~= nil and (collection.data.deleted == 1 or collection.data.deleted == true) then
                collections[key] = nil
            else
                collections[key] = collection
            end
        end
    end)
    if e ~= nil then return e end
    API.setCollections(collections)

    API.setLibraryVersion(r)
    API.settings:flush()

    return nil
end

-- If a tag is set, ensure all entries actually have that tag and it has not been removed
-- If no tag is set, just remove all deleted entries from the library
function API.purgeEntries()

end

function API.getDirAndPath(attachmentKey)
    local items = API.getItems()
    local attachment = items[attachmentKey]

    if attachment == nil or attachment.data == nil then
        return nil, nil
    end

    local dirKey = attachment.data.parentItem or attachmentKey
    local filename = attachment.data.filename
    if not is_valid_key(dirKey) or not is_safe_filename(filename) then
        return nil, nil
    end

    local targetDir = API.storage_dir .. "/" .. dirKey
    local targetPath = targetDir .. "/" .. filename

    return targetDir, targetPath
end

-- Downloads an attachment file to the correct directory and returns the path.
-- If the local version is up to date, no network request is made.
-- Before the download, the download_callback is called.
-- Returns tuple with path and error, if path is correct then error is nil.
function API.downloadAndGetPath(key, download_callback)
    local e, api_key, user_id = API.ensureKeyAndID()
    if e ~= nil then return nil, e end

    local items = API.getItems()
    if items[key] == nil then
        return nil, "Error: the requested file can not be found in the database"
    end
    local item = items[key]

    if item.data.itemType ~= "attachment" then
        return nil, "Error: this item is not an attachment"
    end

    if item.data.linkMode == "linked_file" then
        return nil, "Error: this item is a linked attachment. Linked attachments are currently unsupported."
    end

    if item.data.linkMode ~= "imported_file" then
        return nil, "Error: unsupported link mode '" .. tostring(item.data.linkMode) .. "'."
    end

    local attachment = item

    if not is_valid_key(key) then
        return nil, "Error: invalid item key"
    end

    local targetDir, targetPath = API.getDirAndPath(key)
    if targetDir == nil then
        return nil, "Error: attachment has a missing or invalid file name"
    end
    lfs.mkdir(targetDir)

    local local_version = tonumber(file_slurp(targetDir .. "/version"))

    if local_version ~= nil and local_version >= attachment.version and file_exists(targetPath) then
        return targetPath, nil -- all done, local file is up to date
    end

    if download_callback ~= nil then download_callback() end

    if API.settings:isTrue("webdav_enabled") then
        local result, errormsg = API.downloadWebDAV(key, targetDir, targetPath)
        if result == nil then
            return nil, errormsg
        end
    else
        local url = "https://api.zotero.org/users/" .. API.getUserID() .. "/items/" .. key .. "/file"
        print("Fetching " .. url)

        -- Download to a temporary file first so a failed request does not
        -- leave an error page where the document should be.
        local partPath = targetPath .. ".part"
        local f = io.open(partPath, "wb")
        if f == nil then
            return nil, "Error: could not open " .. partPath .. " for writing"
        end

        local r, c, h = http.request {
            url = url,
            headers = API.getHeaders(api_key),
            redirect = true,
            sink = ltn12.sink.file(f)
        }
        close_quietly(f)

        local e = API.verifyResponse(r, c)
        if e ~= nil then
            remove_quietly(partPath)
            return nil, e
        end

        remove_quietly(targetPath)
        local ok, rename_err = os.rename(partPath, targetPath)
        if not ok then
            remove_quietly(partPath)
            return nil, "Error: could not move downloaded file: " .. tostring(rename_err)
        end
    end

    local versionFile = io.open(targetDir .. "/version", "w")
    if versionFile == nil then
        return nil, "Could not write version file"
    end
    versionFile:write(tostring(attachment.version))
    versionFile:close()

    return targetPath, nil
end

function API.downloadWebDAV(key, targetDir, targetPath)
    if API.getWebDAVUrl() == nil then
        return nil, "WebDAV url not set"
    end
    local url = API.getWebDAVUrl() .. "/" .. key .. ".zip"
    local headers = API.getWebDAVHeaders()
    local zipPath = targetDir .. "/" .. key .. ".zip"
    print("Fetching URL " .. url)
    local f = io.open(zipPath, "wb")
    if f == nil then
        return nil, "Could not open " .. zipPath .. " for writing"
    end

    local r, c, h = http.request {
        method = "GET",
        url = url,
        headers = headers,
        redirect = true,
        sink = ltn12.sink.file(f)
    }
    close_quietly(f)

    if r == nil then
        remove_quietly(zipPath)
        return nil, "Download failed: " .. tostring(c)
    elseif c ~= 200 then
        remove_quietly(zipPath)
        return nil, "Download failed with status code " .. tostring(c)
    end

    -- Zotero WebDAV storage packs documents inside a zipfile
    local zip_cmd = "unzip -qq -o " .. shell_quote(zipPath) .. " -d " .. shell_quote(targetDir)
    print("Unzipping with " .. zip_cmd)
    local unzipped = execute_succeeded(os.execute(zip_cmd))
    remove_quietly(zipPath)

    if not unzipped then
        return nil, "Unzipping failed"
    end

    if not file_exists(targetPath) then
        return nil, "Unzipping succeeded, but the expected file was not found in the archive"
    end

    return targetPath
end

function API.getWebDAVHeaders()
    local user = API.getWebDAVUser() or ""
    local pass = API.getWebDAVPassword() or ""

    return {
        ["Authorization"] = "Basic " .. sha2.bin_to_base64(user .. ":" .. pass)
    }
end

-- Display name for an attachment whose parent item is known.
local function parent_display_name(parentItem)
    local author = (parentItem.meta and parentItem.meta.creatorSummary) or "Unknown"
    local title = (parentItem.data and parentItem.data.title) or "Untitled"
    return author .. " - " .. title
end

-- Display name for a standalone attachment (without parent item).
local function standalone_display_name(item, key)
    return item.data.title or item.data.filename or key
end

-- Return a table of entries of a collection.
--
-- If key is nil, entries of the root collection will be given.
-- Each entry is a table with at least two values, the key and name.
-- Collections will have a display name that ends with a slash and contain true
-- under the key "collection" in their table.
function API.displayCollection(key)
    local result = {}

    -- Get list of collections
    local collections = API.getCollections()
    for k, collection in pairs(collections) do
        if collection.data ~= nil and (
            (key == nil and collection.data.parentCollection == false) or
            (key ~= nil and collection.data.parentCollection == key)) then
            table.insert(result, {
                ["key"] = k,
                ["text"] = (collection.data.name or k) .. "/",
                ["collection"] = true
            })
        end
    end
    -- Sort collections by name
    local comparator = function(a,b)
        return (a["text"] < b["text"])
    end
    table.sort(result, comparator)

    -- Get list of items
    -- Careful: linear search. Can be optimized quite a bit!
    local items = API.getItems()
    local collectionItems = {}

    for k, item in pairs(items) do
        if item.data ~= nil and item.data.itemType == "attachment"
            and table_contains(SUPPORTED_MEDIA_TYPES, item.data.contentType ) then

            if item.data.parentItem ~= nil then
                -- if we have a parent item, check whether it belongs to the collection
                -- we search for
                local parentItem = items[item.data.parentItem]
                if parentItem ~= nil and parentItem.data ~= nil
                    and parentItem.data.collections ~= nil
                    and table_contains(parentItem.data.collections, key) then
                    table.insert(collectionItems, {
                        ["key"] = k,
                        ["text"] = parent_display_name(parentItem)
                    })
                end
            else
                -- item does not have metadata header
                if item.data.collections ~= nil
                    and table_contains(item.data.collections, key) then
                    table.insert(collectionItems, {
                        ["key"] = k,
                        ["text"] = standalone_display_name(item, k)
                    })
                end
            end
        end
    end
    table.sort(collectionItems, comparator)

    -- Join collections and items together and return it
    return joinTables(result, collectionItems)
end

function API.displaySearchResults(query)
    query = query or ""
    print("displaySearchResults for " .. query)
    -- Every word of the query must appear, in order. Words are escaped so that
    -- characters like "+", "(" or "%" are matched literally.
    local words = {}
    for word in string.gmatch(string.lower(query), "%S+") do
        table.insert(words, escape_pattern(word))
    end
    local queryRegex = table.concat(words, ".*")
    print("Searching for " .. queryRegex)
    -- Careful: linear search. Can be optimized quite a bit!
    local items = API.getItems()
    local results = {}

    for k, item in pairs(items) do
        if item.data ~= nil and item.data.itemType == "attachment"
            and table_contains(SUPPORTED_MEDIA_TYPES, item.data.contentType ) then
            if item.data.parentItem ~= nil and items[item.data.parentItem] ~= nil then
                local parentItem = items[item.data.parentItem]
                if parentItem.data ~= nil then
                    local name = parent_display_name(parentItem)

                    if parentItem.data.DOI ~= nil and parentItem.data.DOI ~= "" then
                        name = name .. " - " .. parentItem.data.DOI
                    end

                    if string.match(string.lower(name), queryRegex) then
                        table.insert(results, {
                            ["key"] = k,
                            ["text"] = name
                        })
                    end
                end
            else
                -- item does not have metadata header, match against title directly
                local title = standalone_display_name(item, k)
                if string.match(string.lower(title), queryRegex) then
                        table.insert(results, {
                            ["key"] = k,
                            ["text"] = title
                        })
                end
            end
        end
    end

    return results
end


-- Output the timezone-agnostic timestamp, since KOReader uses timestamps with
-- local time.
function API.addTimezone(timestamp)
    local year, month, day, hour, minute, second = string.match(timestamp,
        "(%d%d%d%d)-(%d%d)-(%d%d) (%d%d):(%d%d):(%d%d)")
    local time = {
        ["year"] = year,
        ["month"] = month,
        ["day"] = day,
        ["hour"] = hour,
        ["min"] = minute,
        ["sec"] = second
    }

    return os.date("!%Y-%m-%dT%H:%M:%SZ", os.time(time))
end

function API.localTimezone(timestamp)
end

function API.compareTimestamps(zoteroTimestamp, koreaderTimestamp)
    local a,b = zoteroTimestamp, API.addTimezone(koreaderTimestamp)

    if a == b then
       return 0
    elseif a < b then
        return -1
    else
        return 1
    end
end

function API.syncModifiedItems()
    local modItems = API.getModifiedItems()
end

function API.resetSyncState()
    API.setItems({})
    API.setCollections({})
    API.setLibraryVersion(0)
end

return API

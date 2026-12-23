module("luci.controller.autoupdate", package.seeall)

local LOG_FILE    = "/tmp/autoupdate.log"
local PID_FILE    = "/tmp/autoupgrade.pid"
local EXIT_FILE   = "/tmp/autoupgrade.exitcode"
local MODE_FILE   = "/tmp/autoupgrade.mode"
local COMPARE_FILE = "/tmp/compare_version"
local MAX_LOG_BYTES = 131072

function index()
    entry({"admin", "system", "autoupdate"}, cbi("autoupdate/autoupdate"), _("AutoUpdate"), 60)
    entry({"admin", "system", "autoupdate", "do_check"}, call("action_check")).leaf = true
    entry({"admin", "system", "autoupdate", "do_upgrade"}, call("action_upgrade")).leaf = true
    entry({"admin", "system", "autoupdate", "check_status"}, call("action_check_status")).leaf = true
    entry({"admin", "system", "autoupdate", "get_log"}, call("action_get_log")).leaf = true
end

local function read_file(path)
    local f = io.open(path, "r")
    if f then
        local content = f:read("*a")
        f:close()
        return content
    end
    return nil
end

local function write_file(path, content)
    local f = io.open(path, "w")
    if f then
        f:write(content)
        f:close()
        return true
    end
    return false
end

local function is_upgrade_running()
    local pid = read_file(PID_FILE)
    return pid and tonumber(pid) and nixio.kill(tonumber(pid), 0)
end

local function start_background(command, mode)
    os.execute("rm -f " .. PID_FILE .. " " .. EXIT_FILE .. " " .. MODE_FILE)
    write_file(MODE_FILE, mode)

    -- 后台进程只写退出码，PID/MODE 文件交由 check_status 读取后统一清理。
    -- 若在此处提前 rm MODE_FILE，短时任务（如 AutoUpdate -c）结束时会先删掉
    -- MODE_FILE 再被 check_status 读取，导致 mode 回落为 "upgrade"，
    -- 把"检查到新版本"误报成"升级成功"而永不触发下载。
    local cmd = string.format(
        "(%s > %s 2>&1; "..
        "echo $? > %s) & "..
        "echo $! > %s",
        command, LOG_FILE, EXIT_FILE, PID_FILE
    )
    return os.execute(cmd) == 0
end

-- 从日志尾部截取时避免破坏 UTF-8 字符边界
local function utf8_safe_tail(s)
    local n = #s
    while n > 0 and s:byte(n) >= 0x80 and s:byte(n) <= 0xBF do
        n = n - 1
    end
    if n > 0 then
        local b = s:byte(n)
        local need = (b >= 0xF0) and 4 or (b >= 0xE0) and 3 or (b >= 0xC0) and 2 or 1
        if n - 1 + need > #s then
            n = n - 1
        end
    end
    return s:sub(1, n)
end

function action_check()
    if is_upgrade_running() then
        luci.http.write_json({
            success = false,
            message = "系统正在升级中，请稍后再试",
            is_upgrading = true
        })
        return
    end

    os.execute("rm -f " .. COMPARE_FILE .. " /tmp/autoupdate.lock /tmp/autoupgrade.*")
    local started = start_background("AutoUpdate -c", "check")

    luci.http.prepare_content("application/json")
    luci.http.write_json({
        success = started,
        started = started,
        message = started and "正在检测云端版本..." or "检测进程启动失败",
        is_upgrading = started,
        running = started,
        mode = "check"
    })
end

function action_upgrade()
    if is_upgrade_running() then
        luci.http.write_json({
            success = false,
            message = "已有升级进程正在运行",
            is_upgrading = true
        })
        return
    end

    local use_no_config = luci.sys.exec("uci get autoupdate.@login[0].use_no_config_update 2>/dev/null"):match("1")
    local upgrade_cmd = use_no_config and "AutoUpdate -k" or "AutoUpdate -u"

    if not start_background(upgrade_cmd, "upgrade") then
        luci.http.write_json({
            success = false,
            message = "进程启动失败",
            is_upgrading = false
        })
        return
    end

    -- Verify PID
    for _ = 1, 3 do
        local pid = read_file(PID_FILE)
        if pid then
            luci.http.write_json({
                success = true,
                message = "后台升级进程已启动(PID:" .. pid .. ")",
                pid = tonumber(pid),
                is_upgrading = true,
                running = true,
                mode = "upgrade"
            })
            return
        end
        nixio.nanosleep(0.5)
    end

    luci.http.write_json({
        success = false,
        message = "无法确认进程状态",
        is_upgrading = false
    })
end

function action_check_status()
    local response = {}
    local exit_code = read_file(EXIT_FILE)
    local mode = read_file(MODE_FILE) or "upgrade"

    if exit_code then
        os.remove(EXIT_FILE)
        os.remove(PID_FILE)
        os.remove(MODE_FILE)
        exit_code = tonumber(exit_code:match("%d+")) or -1

        if mode == "check" then
            local has_update = nixio.fs.access(COMPARE_FILE) ~= nil
            response = {
                running = false,
                success = exit_code == 0,
                has_update = has_update,
                message = exit_code ~= 0 and "检测失败,请查看日志/tmp/autoupdate.log" or
                          (has_update and "发现新版本，是否立即升级？" or "当前已是最新版本"),
                is_upgrading = false,
                mode = "check"
            }
        else
            response = {
                running = false,
                success = exit_code == 0,
                message = exit_code == 0 and "升级成功,稍后请手动刷新页面..." or
                          exit_code == 1 and "升级失败,请查看日志/tmp/autoupdate.log" or
                          "异常退出码：" .. exit_code,
                is_upgrading = false,
                mode = "upgrade"
            }
        end
    else
        local pid = read_file(PID_FILE)
        if pid and nixio.kill(tonumber(pid), 0) then
            response = {
                running = true,
                message = mode == "check" and "正在检测云端版本" or "升级进行中",
                is_upgrading = true,
                mode = mode
            }
        else
            response = {
                running = false,
                success = false,
                message = pid and "进程异常终止" or "无进行中的升级",
                is_upgrading = false,
                mode = mode
            }
            os.remove(PID_FILE)
            os.remove(MODE_FILE)
        end
    end

    luci.http.prepare_content("application/json")
    luci.http.write_json(response)
end

function action_get_log()
    local content = ""
    local size = 0
    local truncated = false
    local f = io.open(LOG_FILE, "rb")

    if f then
        size = f:seek("end") or 0
        local start = math.max(0, size - MAX_LOG_BYTES)
        truncated = start > 0
        f:seek("set", start)
        content = f:read("*a") or ""
        f:close()

        if truncated then
            -- 丢弃开头可能残留的 UTF-8 续字节
            local i = 1
            while i <= #content and content:byte(i) >= 0x80 and content:byte(i) <= 0xBF do
                i = i + 1
            end
            content = utf8_safe_tail(content:sub(i))
        end
    end

    luci.http.prepare_content("application/json")
    luci.http.write_json({
        log = content,
        size = size,
        truncated = truncated,
        running = is_upgrade_running() or false,
        mode = read_file(MODE_FILE) or ""
    })
end

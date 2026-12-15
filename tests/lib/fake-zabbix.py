#!/usr/bin/env python3
"""A fake Zabbix JSON-RPC server, just complete enough for orbit's three Zabbix
jobs (targets-sync, sso-config and noc-readonly-role-sync), shared by all
suites so their picture of the API cannot drift apart.

Not a mock library and not a recording: a small state machine over the fifteen
methods the scripts actually call, so a test can assert on the STATE Zabbix
would be left in ("the host is disabled, and still exists") rather than on the
sequence of calls the script happened to make. Call sequences are recorded too,
but only for the assertions that are genuinely about calls - "host.delete was
never invoked" was the whole point of the retired host sweep test.

Reads one JSON-RPC request on stdin, writes one response on stdout, and keeps
state in the file named by ZBX_STATE.
"""
import json
import os
import sys

STATE = os.environ["ZBX_STATE"]


def load():
    with open(STATE) as f:
        return json.load(f)


def save(s):
    with open(STATE, "w") as f:
        json.dump(s, f)


def out(payload):
    print(json.dumps(payload))
    sys.exit(0)


def result(req, value):
    out({"jsonrpc": "2.0", "result": value, "id": req.get("id", 1)})


def error(req, message, data=""):
    out({"jsonrpc": "2.0",
         "error": {"code": -32602, "message": message, "data": data},
         "id": req.get("id", 1)})


def main():
    req = json.loads(sys.stdin.read())
    method = req.get("method", "")
    params = req.get("params", {})
    s = load()
    s["calls"].append(method)
    # Params are recorded as well as method names because some assertions are
    # about what was NOT sent: ORB-ZSSO-03 is the whole reason - it proves
    # authentication_type is never included in an authentication.update, since
    # setting it would remove internal login and take the break-glass path with it.
    s["params_log"].append({"method": method, "params": params})

    # A method the script calls but this fake does not know about is a test
    # bug that must not look like a script bug: fail loudly rather than
    # returning a plausible empty result.
    if method not in HANDLERS:
        save(s)
        error(req, "unsupported by fake-zabbix: " + method)

    HANDLERS[method](req, params, s)


def m_login(req, p, s):
    if p.get("username") != s["auth"]["user"] or p.get("password") != s["auth"]["password"]:
        save(s)
        error(req, "Incorrect user name or password or account is temporarily blocked.")
    save(s)
    result(req, "session-token-0123456789abcdef")


def m_logout(req, p, s):
    save(s)
    result(req, True)


def m_housekeeping_update(req, p, s):
    s["housekeeping"].update(p)
    save(s)
    result(req, list(p.keys()))


def m_usermacro_get(req, p, s):
    wanted = p.get("filter", {}).get("macro", [])
    # One method, two scopes. Real Zabbix decides by the globalmacro flag, and
    # so does this: a host-scoped get that answered with global macros would
    # make "the override is already there" true everywhere, which is precisely
    # the mistake a test of the override has to be able to catch.
    if p.get("globalmacro"):
        hits = [{"globalmacroid": v["id"], "macro": k, "value": v["value"]}
                for k, v in s["macros"].items() if k in wanted]
        save(s)
        result(req, hits)
        return
    hostids = [str(h) for h in p.get("hostids", [])]
    hits = [{"hostmacroid": mid, "macro": m["macro"],
             "value": m["value"], "hostid": m["hostid"]}
            for mid, m in s.setdefault("hostmacros", {}).items()
            if m["hostid"] in hostids and m["macro"] in wanted]
    save(s)
    result(req, hits)


def m_usermacro_create(req, p, s):
    hm = s.setdefault("hostmacros", {})
    if any(m["hostid"] == str(p["hostid"]) and m["macro"] == p["macro"]
           for m in hm.values()):
        save(s)
        error(req, "Macro \"%s\" already exists on host." % p["macro"])
    mid = str(500 + len(hm))
    hm[mid] = {"hostid": str(p["hostid"]), "macro": p["macro"],
               "value": p["value"], "type": p.get("type", 0)}
    save(s)
    result(req, {"hostmacroids": [mid]})


def m_usermacro_update(req, p, s):
    hm = s.setdefault("hostmacros", {})
    mid = str(p["hostmacroid"])
    if mid not in hm:
        save(s)
        error(req, "No permissions to referred object or it does not exist!")
    hm[mid]["value"] = p["value"]
    hm[mid]["type"] = p.get("type", hm[mid]["type"])
    save(s)
    result(req, {"hostmacroids": [mid]})


def m_usermacro_delete(req, p, s):
    hm = s.setdefault("hostmacros", {})
    gone = [str(i) for i in p if str(i) in hm]
    for i in gone:
        del hm[i]
    save(s)
    result(req, {"hostmacroids": gone})


def m_usermacro_createglobal(req, p, s):
    macro = p["macro"]
    if macro in s["macros"]:
        save(s)
        error(req, "Macro \"%s\" already exists." % macro)
    s["macros"][macro] = {"id": str(100 + len(s["macros"])),
                          "value": p["value"], "type": p["type"]}
    save(s)
    result(req, {"globalmacroids": [s["macros"][macro]["id"]]})


def m_usermacro_updateglobal(req, p, s):
    for k, v in s["macros"].items():
        if v["id"] == p["globalmacroid"]:
            v["value"] = p["value"]
            v["type"] = p["type"]
            save(s)
            result(req, {"globalmacroids": [p["globalmacroid"]]})
    save(s)
    error(req, "No permissions to referred object or it does not exist!")


def m_hostgroup_get(req, p, s):
    names = p.get("filter", {}).get("name", [])
    save(s)
    result(req, [{"groupid": g["groupid"], "name": g["name"]}
                 for g in s["groups"] if g["name"] in names])


def m_hostgroup_create(req, p, s):
    gid = str(10 + len(s["groups"]))
    s["groups"].append({"groupid": gid, "name": p["name"]})
    save(s)
    result(req, {"groupids": [gid]})


def m_template_get(req, p, s):
    names = p.get("filter", {}).get("host", [])
    save(s)
    result(req, [{"templateid": t["templateid"], "host": t["host"]}
                 for t in s["templates"] if t["host"] in names])


def m_host_get(req, p, s):
    hosts = s["hosts"]
    names = p.get("filter", {}).get("host", [])
    if names:
        hosts = [h for h in hosts if h["host"] in names]
    if p.get("groupids"):
        want = [str(g) for g in p["groupids"]]
        hosts = [h for h in hosts if set(h["groupids"]) & set(want)]
    # tags with operator 1 is Zabbix's "Equals" - the sweep's scope, and the
    # single most important behaviour this fake reproduces faithfully.
    for tag in p.get("tags", []):
        hosts = [h for h in hosts
                 if any(t["tag"] == tag["tag"] and t["value"] == tag["value"]
                        for t in h.get("tags", []))]
    out = [{"hostid": h["hostid"], "host": h["host"], "status": h["status"],
            "interfaces": h["interfaces"]} for h in hosts]
    # selectTags returns what the host ACTUALLY carries. The tag reconcile
    # reads this to merge rather than overwrite, so a fake that echoed the
    # request could never show a tag it was about to destroy.
    if p.get("selectTags"):
        for row, h in zip(out, hosts):
            row["tags"] = h.get("tags", [])
    # parentTemplates is what the host ACTUALLY carries, resolved back to names
    # - the drift report compares those against the feed, so a fake that echoed
    # the request instead of the stored state could never show a difference.
    if p.get("selectParentTemplates"):
        by_id = {t["templateid"]: t["host"] for t in s["templates"]}
        for row, h in zip(out, hosts):
            row["parentTemplates"] = [
                {"templateid": tid, "host": by_id.get(tid, tid)}
                for tid in h.get("templateids", [])]
    save(s)
    result(req, out)


def m_host_create(req, p, s):
    if any(h["host"] == p["host"] for h in s["hosts"]):
        save(s)
        error(req, "Host with the same name \"%s\" already exists." % p["host"])
    hid = str(1000 + len(s["hosts"]))
    ifaces = []
    for i, iface in enumerate(p.get("interfaces", [])):
        d = dict(iface)
        d["interfaceid"] = str(2000 + len(s["hosts"]) * 10 + i)
        ifaces.append(d)
    s["hosts"].append({
        "hostid": hid, "host": p["host"], "name": p.get("name", p["host"]),
        "status": "0", "interfaces": ifaces,
        "groupids": [g["groupid"] for g in p.get("groups", [])],
        "templateids": [t["templateid"] for t in p.get("templates", [])],
        "tags": p.get("tags", []),
    })
    save(s)
    result(req, {"hostids": [hid]})


def m_host_update(req, p, s):
    for h in s["hosts"]:
        if h["hostid"] == p["hostid"]:
            if "status" in p:
                h["status"] = p["status"]
            # REPLACES the whole tag set - that is real Zabbix behaviour, and
            # it is the hazard the tag reconcile exists to survive. A fake that
            # merged here would quietly bless a script that destroys the
            # managed-by tag, and with it the disable sweep's entire scope.
            if "tags" in p:
                h["tags"] = p["tags"]
            save(s)
            result(req, {"hostids": [p["hostid"]]})
    save(s)
    error(req, "No permissions to referred object or it does not exist!")


def m_problem_get(req, p, s):
    # Open problems only, as real problem.get returns by default. State keys are
    # read with .get so suites whose fixtures predate ticket need no edit.
    ids = p.get("hostids")
    rows = [x for x in s.get("problems", [])
            if not x.get("closed") and (ids is None or x["hostid"] in ids)]
    result(req, [{"eventid": x["eventid"], "objectid": x["objectid"]} for x in rows])


def m_trigger_get(req, p, s):
    ids = p.get("triggerids")
    rows = [t for t in s.get("triggers", []) if ids is None or t["triggerid"] in ids]
    result(req, [dict(t) for t in rows])


def m_trigger_update(req, p, s):
    # Updating a templated (inherited) trigger is refused by real Zabbix, which
    # is why the script must walk to the ROOT of the chain; and an update on a
    # root propagates down to every trigger inheriting from it.
    for t in s.get("triggers", []):
        if t["triggerid"] == p["triggerid"]:
            if t.get("templateid", "0") != "0":
                error(req, "Cannot update templated trigger", t["triggerid"])
            if "manual_close" in p:
                t["manual_close"] = p["manual_close"]
                for c in s["triggers"]:
                    if c.get("templateid") == t["triggerid"]:
                        c["manual_close"] = p["manual_close"]
            save(s)
            result(req, {"triggerids": [p["triggerid"]]})
    error(req, "No permissions to referred object or it does not exist!")


def m_event_acknowledge(req, p, s):
    # action 1 = close. Real Zabbix refuses it unless the trigger allows manual
    # close - the precondition the script has to arrange.
    for ev in p["eventids"]:
        pr = next((x for x in s.get("problems", []) if x["eventid"] == ev), None)
        if pr is None:
            error(req, "No permissions to referred object or it does not exist!")
        trig = next(t for t in s["triggers"] if t["triggerid"] == pr["objectid"])
        if p.get("action", 0) & 1 and trig.get("manual_close") != "1":
            error(req, "Cannot close problem: trigger does not allow manual close", ev)
        pr["closed"] = True
    save(s)
    result(req, {"eventids": [int(e) for e in p["eventids"]]})


def m_host_delete(req, p, s):
    # Present so that a script which tries to delete gets a working delete
    # rather than an "unsupported method" error. A suite that only proved
    # delete FAILS would prove nothing about a script that never calls it.
    ids = p if isinstance(p, list) else [p]
    s["hosts"] = [h for h in s["hosts"] if h["hostid"] not in [str(i) for i in ids]]
    save(s)
    result(req, {"hostids": [str(i) for i in ids]})


def m_hostinterface_update(req, p, s):
    for h in s["hosts"]:
        for i in h["interfaces"]:
            if i.get("interfaceid") == p["interfaceid"]:
                i["ip"] = p["ip"]
                if "port" in p:
                    i["port"] = p["port"]
                save(s)
                result(req, {"interfaceids": [p["interfaceid"]]})
    save(s)
    error(req, "No permissions to referred object or it does not exist!")


def m_userdirectory_get(req, p, s):
    save(s)
    result(req, [{"userdirectoryid": d["userdirectoryid"], "name": d["name"]}
                 for d in s["userdirectories"]])


def m_userdirectory_create(req, p, s):
    did = str(20 + len(s["userdirectories"]))
    d = dict(p)
    d["userdirectoryid"] = did
    s["userdirectories"].append(d)
    save(s)
    result(req, {"userdirectoryids": [did]})


def m_userdirectory_update(req, p, s):
    for d in s["userdirectories"]:
        if d["userdirectoryid"] == p.get("userdirectoryid"):
            # Zabbix rejects a change of idp_type on an existing directory; the
            # fake refuses it too, so a script that stopped stripping the field
            # fails here rather than silently passing.
            if "idp_type" in p:
                save(s)
                error(req, "Incorrect value for field \"idp_type\": cannot be changed.")
            d.update(p)
            save(s)
            result(req, {"userdirectoryids": [p["userdirectoryid"]]})
    save(s)
    error(req, "No permissions to referred object or it does not exist!")


def m_authentication_update(req, p, s):
    s["authentication"].update(p)
    save(s)
    result(req, list(p.keys()))


def m_role_get(req, p, s):
    roles = s.setdefault("roles", [])
    names = p.get("filter", {}).get("name", [])
    ids = [str(i) for i in p.get("roleids", [])]
    rows = [r for r in roles
            if (not names or r["name"] in names)
            and (not ids or str(r["roleid"]) in ids)]
    out = [{"roleid": r["roleid"], "name": r["name"]} for r in rows]
    # `rules` is NOT a legal output field on a real engine - the allow-list
    # arrives only via selectRules, so the fake refuses the old shape too.
    if "rules" in p.get("output", []):
        save(s)
        error(req, "Invalid params.",
              "Invalid parameter \"/output/3\": value must be one of "
              "\"roleid\", \"name\", \"type\", \"readonly\".")
    if p.get("selectRules"):
        for row, r in zip(out, rows):
            row["rules"] = r.get("rules", {})
    save(s)
    result(req, out)


def m_role_update(req, p, s):
    for r in s.setdefault("roles", []):
        if str(r["roleid"]) == str(p.get("roleid")):
            # A partial rules object merges: sending only {"api": [...]}
            # leaves ui/modules/actions alone, which is real 7.4 behaviour
            # and the property the reconciler relies on to stay narrow.
            for k, v in (p.get("rules") or {}).items():
                r.setdefault("rules", {})[k] = v
            save(s)
            result(req, {"roleids": [r["roleid"]]})
    save(s)
    error(req, "No permissions to referred object or it does not exist!")


def m_usergroup_get(req, p, s):
    groups = s.setdefault("usergroups", [])
    names = p.get("filter", {}).get("name", [])
    ids = [str(i) for i in p.get("usrgrpids", [])]
    rows = [g for g in groups
            if (not names or g["name"] in names)
            and (not ids or str(g["usrgrpid"]) in ids)]
    out = [{"usrgrpid": g["usrgrpid"], "name": g["name"]} for g in rows]
    # Bare `rights` is the pre-7.0 shape; the engine answers hostgroup_rights
    # only via selectHostGroupRights now.
    if p.get("selectHostGroupRights"):
        for row, g in zip(out, rows):
            row["hostgroup_rights"] = g.get("hostgroup_rights", [])
    save(s)
    result(req, out)


def m_usergroup_update(req, p, s):
    for g in s.setdefault("usergroups", []):
        if str(g["usrgrpid"]) == str(p.get("usrgrpid")):
            g["hostgroup_rights"] = [
                {"id": str(r["id"]), "permission": str(r["permission"])}
                for r in p.get("hostgroup_rights", [])]
            save(s)
            result(req, {"usrgrpids": [g["usrgrpid"]]})
    save(s)
    error(req, "No permissions to referred object or it does not exist!")


HANDLERS = {
    "user.login": m_login,
    "userdirectory.get": m_userdirectory_get,
    "userdirectory.create": m_userdirectory_create,
    "userdirectory.update": m_userdirectory_update,
    "authentication.update": m_authentication_update,
    "housekeeping.update": m_housekeeping_update,
    "usermacro.get": m_usermacro_get,
    "usermacro.create": m_usermacro_create,
    "usermacro.update": m_usermacro_update,
    "usermacro.delete": m_usermacro_delete,
    "usermacro.createglobal": m_usermacro_createglobal,
    "usermacro.updateglobal": m_usermacro_updateglobal,
    "hostgroup.get": m_hostgroup_get,
    "hostgroup.create": m_hostgroup_create,
    "template.get": m_template_get,
    "host.get": m_host_get,
    "host.create": m_host_create,
    "host.update": m_host_update,
    "host.delete": m_host_delete,
    "problem.get": m_problem_get,
    "trigger.get": m_trigger_get,
    "trigger.update": m_trigger_update,
    "event.acknowledge": m_event_acknowledge,
    "hostinterface.update": m_hostinterface_update,
    "user.logout": m_logout,
    "role.get": m_role_get,
    "role.update": m_role_update,
    "usergroup.get": m_usergroup_get,
    "usergroup.update": m_usergroup_update,
}

main()

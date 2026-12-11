@testable import Databases
import Foundation
import Testing

private func b(_ text: String) -> RedisReply { .bulk(Data(text.utf8)) }
private func list(_ items: [String]) -> RedisReply { .array(items.map(b)) }

@Test func aRedis7UserReadsWithItsRulesAndSelectors() {
    let reply = RedisReply.array([
        b("flags"), list(["on"]),
        b("passwords"), list(["5e884898da28047151d0e56f8dc6292773603d0d6aabbdd62a11ef721d1542d8"]),
        b("commands"), b("+@read +@connection"),
        b("keys"), b("%R~reports:* ~cache:*"),
        b("channels"), b(""),
        b("selectors"), .array([.array([b("commands"), b("+set"), b("keys"), b("~tmp:*"), b("channels"), b("")])]),
    ])
    let user = RedisSession.aclUser("reports", reply)
    #expect(user.enabled && !user.noPassword && user.passwords == 1)
    #expect(user.commands == "+@read +@connection" && user.keys == "%R~reports:* ~cache:*" && user.channels.isEmpty)
    #expect(user.selectors == ["(+set ~tmp:*)"])
    #expect(user.reach == .reading)
}

@Test func aRedis6UserGetsItsPatternsSigned() {
    let reply = RedisReply.array([
        b("flags"), list(["off", "nopass", "allchannels"]),
        b("passwords"), .array([]),
        b("commands"), b("+@all -flushall"),
        b("keys"), list(["cache:*", "session:*"]),
        b("channels"), list([]),
    ])
    let user = RedisSession.aclUser("old", reply)
    #expect(!user.enabled && user.noPassword && user.passwords == 0)
    #expect(user.keys == "~cache:* ~session:*" && user.channels == "&*")
    #expect(user.reach == .mostly)
    #expect(RedisSession.aclUser("x", .array([b("commands"), b("-@all")])).reach == .nothing)
    #expect(RedisSession.aclUser("x", .array([b("commands"), b("+@all")])).reach == .everything)
    #expect(RedisSession.aclUser("x", .array([b("commands"), b("+get +set")])).reach == .some)
}

@Test func aRefusalReadsFromACLLog() {
    let entry = RedisReply.array([
        b("count"), .integer(3), b("reason"), b("key"), b("context"), b("toplevel"), b("object"), b("secret:1"),
        b("username"), b("reports"), b("age-seconds"), .double("12.5"), b("client-info"), b("id=7 addr=127.0.0.1:52410 laddr=127.0.0.1:6379"),
        b("entry-id"), .integer(4),
    ])
    let denial = RedisSession.denial(0, entry)
    #expect(denial.id == "4" && denial.count == 3 && denial.reason == "key" && denial.object == "secret:1")
    #expect(denial.user == "reports" && denial.age == 12.5 && denial.client == "127.0.0.1:52410")
}

@Test func theACLCommandsThePageSends() {
    #expect(RedisACLCommands.create("reports", password: "pw", template: .readOnly)
            == ["ACL", "SETUSER", "reports", "reset", "on", ">pw", "+@read", "+@connection", "~*", "&*"])
    #expect(RedisACLCommands.create("open", password: "", template: .nothing) == ["ACL", "SETUSER", "open", "reset", "on", "nopass"])
    #expect(RedisACLCommands.rules("reports", commands: "+@read  -keys", keys: "%R~r:*", channels: "")
            == ["ACL", "SETUSER", "reports", "nocommands", "resetkeys", "resetchannels", "+@read", "-keys", "%R~r:*"])
    #expect(RedisACLCommands.password("u", "new") == ["ACL", "SETUSER", "u", "resetpass", ">new"])
    #expect(RedisACLCommands.enable("u", false) == ["ACL", "SETUSER", "u", "off"])
    #expect(RedisACLCommands.delete("u") == ["ACL", "DELUSER", "u"])
}

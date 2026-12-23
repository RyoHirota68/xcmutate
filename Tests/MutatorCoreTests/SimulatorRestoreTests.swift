import Foundation
@testable import MutatorRunner
import Testing

/// `--confirm-kills restore` compares what its copy does not cover. What the system changes by itself on a new
/// simulator (Apple's own App Groups, the calendar of holidays) must stay out of that comparison, and what a test can
/// change must stay in it.
@Suite("Restore fingerprint")
struct SimulatorRestoreTests {
    /// The shape of `simctl listapps`: a property list in the old text format, one entry per app.
    static let listapps = """
    {
        "com.apple.shortcuts" =     {
            ApplicationType = System;
            CFBundleIdentifier = "com.apple.shortcuts";
            GroupContainers =         {
                "group.com.apple.shortcuts" = "file:///devices/X/data/Containers/Shared/AppGroup/A/";
                "group.is.workflow.my.app" = "file:///devices/X/data/Containers/Shared/AppGroup/B/";
                "group.is.workflow.shortcuts" = "file:///devices/X/data/Containers/Shared/AppGroup/C/";
            };
        };
        "com.apple.news" =     {
            ApplicationType = System;
            GroupContainers =         {
                "group.tvappservices.container" = "file:///devices/X/data/Containers/Shared/AppGroup/D/";
                "group.shared.with.a.user.app" = "file:///devices/X/data/Containers/Shared/AppGroup/E/";
            };
        };
        "com.apple.Bridge" =     {
            ApplicationType = System;
        };
        "dev.example.Other" =     {
            ApplicationType = User;
            GroupContainers =         {
                "group.shared.with.a.user.app" = "file:///devices/X/data/Containers/Shared/AppGroup/E/";
                "group.dev.example.other" = "file:///devices/X/data/Containers/Shared/AppGroup/F/";
            };
        };
    }
    """

    @Test func leavesOutTheGroupsOfSystemAppsOnly() {
        let groups = SimulatorRestore.groupsOnlyOfSystemApps(listapps: Self.listapps)
        #expect(groups == ["group.com.apple.shortcuts", "group.is.workflow.my.app", "group.is.workflow.shortcuts",
                           "group.tvappservices.container"])
        // A group that a user's app also has, and the user's own groups, stay in the fingerprint
        #expect(!groups.contains("group.shared.with.a.user.app"))
        #expect(!groups.contains("group.dev.example.other"))
    }

    @Test func outputThatDoesNotParseLeavesNothingOut() {
        #expect(SimulatorRestore.groupsOnlyOfSystemApps(listapps: "").isEmpty)
        #expect(SimulatorRestore.groupsOnlyOfSystemApps(listapps: "An error was encountered processing the command").isEmpty)
        #expect(SimulatorRestore.groupsOnlyOfSystemApps(listapps: "{ \"x\" = ").isEmpty)
    }

    /// The calendar query on a database with the tables and columns it reads, as on an iOS 27.2 simulator: a local
    /// store (type 0), the birthdays' (5) and the subscribed calendars' (4).
    @Test func calendarLeavesOutSubscribedItemsButCountsSubscribedCalendars() throws {
        let sqlite = "/usr/bin/sqlite3"
        guard FileManager.default.isExecutableFile(atPath: sqlite) else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("restore-calendar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("Calendar.sqlitedb").path
        func run(_ sql: String) throws -> String {
            let outcome = try Subprocess.capture([sqlite, database, sql], timeout: 30)
            #expect(outcome.status == 0, "\(outcome.output)")
            return outcome.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func value() throws -> String { try run(SimulatorRestore.calendarQuery) }
        _ = try run("""
            create table Store (ROWID integer primary key, name text, type integer);
            create table Calendar (ROWID integer primary key, store_id integer, title text, external_id text);
            create table CalendarItem (ROWID integer primary key, calendar_id integer, summary text);
            insert into Store values (1, 'Default', 0), (2, 'Other', 5), (4, 'Subscribed Calendars', 4);
            insert into Calendar values (1, 1, 'Default', null), (9, 2, 'Birthdays', null);
            """)
        #expect(try value() == "0 0")

        // What the system does a few minutes after the first boot: the calendar of holidays, with its items. The
        // calendar counts; its items, which the system refreshes, do not
        _ = try run("""
            insert into Calendar values (10, 4, 'Holidays', '__HolidayCalendar__');
            insert into CalendarItem (calendar_id, summary) values (10, 'a'), (10, 'b'), (10, 'c');
            """)
        #expect(try value() == "0 1")
        _ = try run("delete from CalendarItem where summary = 'a'")
        #expect(try value() == "0 1")

        // What a test can do: an event in a calendar it may write to, in the birthdays' calendar, another subscribed
        // calendar, or removing an event
        _ = try run("insert into CalendarItem (calendar_id, summary) values (1, 'event')")
        #expect(try value() == "1 1")
        _ = try run("insert into CalendarItem (calendar_id, summary) values (9, 'birthday')")
        #expect(try value() == "2 1")
        _ = try run("insert into Calendar values (11, 4, 'Subscribed', 'https://example.com/feed.ics')")
        #expect(try value() == "2 2")
        _ = try run("delete from CalendarItem where summary = 'event'")
        #expect(try value() == "1 2")
        // Removing the calendar of holidays (with its items, as EventKit does) is noticed too
        _ = try run("delete from CalendarItem where calendar_id = 10; delete from Calendar where ROWID = 10")
        #expect(try value() == "1 1")
    }

    /// A database without the tables of the query (another runtime's schema): sqlite3 fails, and the fingerprint
    /// uses the next query (all the items) instead of the error text.
    @Test func calendarQueryFailsWithoutTheStoreTable() throws {
        let sqlite = "/usr/bin/sqlite3"
        guard FileManager.default.isExecutableFile(atPath: sqlite) else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("restore-calendar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("Calendar.sqlitedb").path
        _ = try Subprocess.capture([sqlite, database, "create table CalendarItem (ROWID integer primary key, calendar_id integer)"], timeout: 30)
        let outcome = try Subprocess.capture([sqlite, "-readonly", database, SimulatorRestore.calendarQuery], timeout: 30)
        #expect(outcome.status != 0)
    }

    /// A daemon that did not end after SIGTERM is killed only while its pid still names it: its name is compared with
    /// what the kernel gives (`p_comm`). The runtime's path may contain spaces.
    @Test func daemonNameIsFoundInPathsWithSpaces() {
        #expect(SimulatorRestore.daemonName("/Library/Runtimes/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot/usr/sbin/cfprefsd daemon") == "cfprefsd")
        #expect(SimulatorRestore.daemonName("/Library/Runtimes/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot/usr/libexec/securityd") == "securityd")
        #expect(SimulatorRestore.daemonName("/usr/libexec/securityd_helper") == nil)
        #expect(SimulatorRestore.daemonName("/usr/sbin/notcfprefsd") == nil)
    }

    #if canImport(Darwin)
    @Test func processInfoComesFromTheKernel() throws {
        let me = try #require(SimulatorRestore.processInfo(getpid()))
        #expect(me.ppid == getppid())
        #expect(!me.zombie)
        #expect(!me.name.isEmpty)
        #expect(SimulatorRestore.processInfo(-1) == nil)
    }
    #endif
}

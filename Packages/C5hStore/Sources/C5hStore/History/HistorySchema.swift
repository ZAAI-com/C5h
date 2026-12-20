import GRDB

enum HistorySchema {
    static func create(_ db: GRDB.Database) throws {
        for table in ["scheduled_prompts", "planned_windows", "command_runs"] {
            try db.alter(table: table) { $0.add(column: "profile_id", .text) }
        }
        try db.execute(
            sql: """
                CREATE TABLE legacy_default_identity AS
                    SELECT provider_id, min(account_key) AS identity FROM usage_snapshots
                    WHERE account_key IS NOT NULL GROUP BY provider_id HAVING count(DISTINCT account_key)=1;
                CREATE TABLE collection_settings(scope TEXT PRIMARY KEY, policy BLOB NOT NULL);
                CREATE TABLE accounts(id TEXT PRIMARY KEY, agent TEXT NOT NULL, identity TEXT NOT NULL,
                    UNIQUE(agent, identity));
                CREATE TABLE connections(id TEXT PRIMARY KEY, agent TEXT NOT NULL, root TEXT NOT NULL,
                    label TEXT NOT NULL, account TEXT REFERENCES accounts(id), color TEXT NOT NULL,
                    icon TEXT NOT NULL, monitored BOOLEAN NOT NULL DEFAULT 1, UNIQUE(agent,root));
                CREATE TABLE sessions(id TEXT PRIMARY KEY, profile TEXT NOT NULL, agent TEXT NOT NULL,
                    account TEXT, attribution TEXT NOT NULL DEFAULT 'Unassigned', parent TEXT,
                    project TEXT, started REAL NOT NULL, ended REAL NOT NULL);
                CREATE INDEX sessions_recent ON sessions(ended DESC,id);
                CREATE INDEX sessions_owner ON sessions(account,ended);
                CREATE TABLE archive_content(id TEXT PRIMARY KEY, payload BLOB, bytes INTEGER NOT NULL);
                CREATE TABLE activity_events(id TEXT PRIMARY KEY, session TEXT NOT NULL REFERENCES sessions(id),
                    category TEXT NOT NULL, time REAL NOT NULL, observed REAL NOT NULL, source TEXT NOT NULL,
                    model TEXT, tool TEXT, content TEXT REFERENCES archive_content(id),
                    input INTEGER, output INTEGER, cacheRead INTEGER, cacheWrite INTEGER, reasoning INTEGER, total INTEGER,
                    duration REAL, context INTEGER, amount REAL, status TEXT);
                CREATE INDEX event_session ON activity_events(session,time);
                CREATE INDEX event_time ON activity_events(time);
                CREATE INDEX event_content ON activity_events(content);
                CREATE INDEX event_source ON activity_events(source);
                CREATE TABLE import_checkpoints(source TEXT PRIMARY KEY, profile TEXT NOT NULL, length INTEGER NOT NULL,
                    modified REAL NOT NULL, signature TEXT NOT NULL, state BLOB NOT NULL);
                CREATE TABLE source_coverage(profile TEXT PRIMARY KEY, scanned REAL, files INTEGER, skipped INTEGER,
                    warning TEXT, refreshed REAL, pollError TEXT, summarized REAL);
                CREATE TABLE history_exclusions(id TEXT PRIMARY KEY);
                CREATE TABLE account_usage_summaries(account TEXT, day TEXT, value BLOB NOT NULL, observed REAL,
                    PRIMARY KEY(account,day));
                CREATE TABLE verified_sessions(session TEXT PRIMARY KEY, profile TEXT, account TEXT, run TEXT);
                CREATE TABLE event_tags(event TEXT REFERENCES activity_events(id) ON DELETE CASCADE, category TEXT,
                    PRIMARY KEY(event,category)) WITHOUT ROWID;
                CREATE TABLE source_events(source TEXT, event TEXT REFERENCES activity_events(id) ON DELETE CASCADE,
                    PRIMARY KEY(source,event)) WITHOUT ROWID;
                CREATE INDEX source_events_by_event ON source_events(event);
                CREATE TABLE account_plan_history(account TEXT, time REAL, plan TEXT, PRIMARY KEY(account,time));
                CREATE TABLE cost_records(id TEXT PRIMARY KEY, account TEXT, kind TEXT, amount REAL,
                    currency TEXT, start REAL, end REAL);
                CREATE TABLE model_pricing(model TEXT, start REAL, currency TEXT, input REAL, output REAL,
                    cacheRead REAL, cacheWrite REAL, PRIMARY KEY(model,start));
                """)
    }
}

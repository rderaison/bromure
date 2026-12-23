CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT, model_config TEXT, started_at REAL, ended_at REAL, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER);
CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, role TEXT, content TEXT, tool_call_id TEXT, tool_calls TEXT, timestamp REAL, display_kind TEXT, display_metadata TEXT);
CREATE TABLE async_delegations (delegation_id TEXT, parent_session_id TEXT, event_json TEXT, result_json TEXT);
INSERT INTO sessions VALUES ('S1','hermes-5','{}',1797760800.0,NULL,1,1,0,0);
INSERT INTO sessions VALUES ('K1','hermes-5','{"_delegate_from": "S1", "_subagent_id": "sa-0-aa", "_delegate_role": "leaf"}',1797760805.0,1797760815.0,900,100,0,0);
INSERT INTO sessions VALUES ('K2','hermes-5','{"_delegate_from": "S1", "_subagent_id": "sa-1-bb"}',1797760805.0,NULL,50,5,0,0);
INSERT INTO sessions VALUES ('K3','hermes-5','{"_delegate_from": "K2", "_subagent_id": "sa-0-cc"}',1797760820.0,1797760830.0,10,1,0,0);
INSERT INTO sessions VALUES ('Z','hermes-5','{"_delegate_from": "S10", "_subagent_id": "sa-9-zz"}',1797760805.0,NULL,1,1,0,0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K1','user','Map the checkout flow

Details',NULL,NULL,1797760805.0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K1','assistant',NULL,NULL,'[{"id": "h1", "type": "function", "function": {"name": "search_files", "arguments": "{\"pattern\": \"applyDiscount\"}"}}]',1797760806.0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K1','tool','x','h1',NULL,1797760807.0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K1','assistant','Applied twice.',NULL,NULL,1797760814.0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K2','user','Fix the discount',NULL,NULL,1797760805.0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K2','assistant','',NULL,'[{"id": "h1", "type": "function", "function": {"name": "terminal", "arguments": "{\"command\": \"npm test\"}"}}]',1797760900.0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K3','user','Read the tests',NULL,NULL,1797760820.0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K3','assistant',NULL,NULL,'[{"id": "h1", "type": "function", "function": {"name": "read_file", "arguments": "{\"path\": \"/w/a.test.ts\"}"}}]',1797760821.0);
INSERT INTO sessions VALUES ('K4','hermes-5','{"_delegate_from": "S1", "_subagent_id": "sa-3-dd"}',1797760806.0,1797760816.0,5,1,0,0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K4','user','Update the changelog',NULL,NULL,1797760806.0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K4','assistant',NULL,NULL,'[{"id": "h1", "type": "function", "function": {"name": "terminal", "arguments": "{\"command\": \"date\"}"}}]',1797760807.0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K4','tool','x','h1',NULL,1797760808.0);
INSERT INTO messages (session_id,role,content,timestamp,display_kind,display_metadata) VALUES ('K4','assistant','This turn did not complete.',1797760815.0,'failed_turn','{"error": "HTTP 400: refused"}');
INSERT INTO sessions VALUES ('K5','hermes-5','{"_delegate_from": "S1", "_subagent_id": "sa-4-ee"}',1797760806.0,1797760817.0,5,1,0,0);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K5','user','Check the links',NULL,NULL,1797760806.0);
INSERT INTO async_delegations VALUES ('d1','S1','{"status": "completed", "results": [{"subagent_id": "sa-4-ee", "status": "interrupted", "summary": ""}]}',NULL);
INSERT INTO messages (session_id,role,content,tool_call_id,tool_calls,timestamp) VALUES ('K2','tool','{"results": [{"subagent_id": "sa-0-cc", "status": "timeout", "error": "gave up", "summary": ""}]}','h0',NULL,1797760831.0);

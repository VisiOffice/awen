package pq

import "core:c"
import "core:strconv"
import "core:strings"

when ODIN_OS == .Linux {
	foreign import libpq "system:pq"
} else when ODIN_OS == .Darwin {
	foreign import libpq "system:pq"
} else when ODIN_OS == .Windows {
	foreign import libpq "system:libpq.lib"
}

PGconn :: struct {}
PGresult :: struct {}
Oid :: c.uint

Conn_Status :: enum c.int {
	OK  = 0,
	BAD = 1,
}

Exec_Status :: enum c.int {
	EMPTY_QUERY    = 0,
	COMMAND_OK     = 1,
	TUPLES_OK      = 2,
	COPY_OUT       = 3,
	COPY_IN        = 4,
	BAD_RESPONSE   = 5,
	NONFATAL_ERROR = 6,
	FATAL_ERROR    = 7,
}

@(default_calling_convention = "c")
foreign libpq {
	PQconnectdb :: proc(conninfo: cstring) -> ^PGconn ---
	PQstatus :: proc(conn: ^PGconn) -> Conn_Status ---
	PQerrorMessage :: proc(conn: ^PGconn) -> cstring ---
	PQfinish :: proc(conn: ^PGconn) ---

	PQexec :: proc(conn: ^PGconn, query: cstring) -> ^PGresult ---
	PQexecParams :: proc(
		conn: ^PGconn,
		command: cstring,
		nParams: c.int,
		paramTypes: [^]Oid,
		paramValues: [^]cstring,
		paramLengths: [^]c.int,
		paramFormats: [^]c.int,
		resultFormat: c.int,
	) -> ^PGresult ---

	PQresultStatus :: proc(res: ^PGresult) -> Exec_Status ---
	PQresultErrorMessage :: proc(res: ^PGresult) -> cstring ---
	PQntuples :: proc(res: ^PGresult) -> c.int ---
	PQnfields :: proc(res: ^PGresult) -> c.int ---
	PQgetvalue :: proc(res: ^PGresult, row_number: c.int, column_number: c.int) -> cstring ---
	PQgetisnull :: proc(res: ^PGresult, row_number: c.int, column_number: c.int) -> c.int ---
	PQclear :: proc(res: ^PGresult) ---
}

Param :: Maybe(string)

connect :: proc(conninfo: string) -> (conn: ^PGconn, err: string) {
	cinfo := strings.clone_to_cstring(conninfo, context.temp_allocator)
	conn = PQconnectdb(cinfo)
	if conn == nil {
		return nil, "libpq: PQconnectdb returned nil"
	}
	if PQstatus(conn) != .OK {
		msg := strings.clone(string(PQerrorMessage(conn)), context.temp_allocator)
		PQfinish(conn)
		return nil, msg
	}
	return conn, ""
}

close :: proc(conn: ^PGconn) {
	if conn != nil {
		PQfinish(conn)
	}
}

result_error :: proc(res: ^PGresult, allocator := context.temp_allocator) -> string {
	if res == nil {
		return "libpq: nil PGresult"
	}
	return strings.clone(string(PQresultErrorMessage(res)), allocator)
}

exec_sql :: proc(conn: ^PGconn, sql: string) -> (err_msg: string) {
	csql := strings.clone_to_cstring(sql, context.temp_allocator)
	res := PQexec(conn, csql)
	if res == nil {
		return strings.clone(string(PQerrorMessage(conn)), context.temp_allocator)
	}
	defer PQclear(res)
	st := PQresultStatus(res)
	if st != .COMMAND_OK && st != .TUPLES_OK && st != .EMPTY_QUERY {
		return result_error(res)
	}
	return ""
}

exec_params :: proc(conn: ^PGconn, sql: string, params: []string) -> (res: ^PGresult, ok: bool) {
	csql := strings.clone_to_cstring(sql, context.temp_allocator)
	if len(params) == 0 {
		res = PQexec(conn, csql)
	} else {
		cparams := make([]cstring, len(params), context.temp_allocator)
		for p, i in params {
			cparams[i] = strings.clone_to_cstring(p, context.temp_allocator)
		}
		res = PQexecParams(conn, csql, c.int(len(params)), nil, raw_data(cparams), nil, nil, 0)
	}
	if res == nil {
		return nil, false
	}
	st := PQresultStatus(res)
	if st != .COMMAND_OK && st != .TUPLES_OK {
		return res, false
	}
	return res, true
}

exec_params_nullable :: proc(conn: ^PGconn, sql: string, params: []Param) -> (res: ^PGresult, ok: bool) {
	csql := strings.clone_to_cstring(sql, context.temp_allocator)
	if len(params) == 0 {
		res = PQexec(conn, csql)
	} else {
		cparams := make([]cstring, len(params), context.temp_allocator)
		for p, i in params {
			if s, has := p.?; has {
				cparams[i] = strings.clone_to_cstring(s, context.temp_allocator)
			} else {
				cparams[i] = nil
			}
		}
		res = PQexecParams(conn, csql, c.int(len(params)), nil, raw_data(cparams), nil, nil, 0)
	}
	if res == nil {
		return nil, false
	}
	st := PQresultStatus(res)
	if st != .COMMAND_OK && st != .TUPLES_OK {
		return res, false
	}
	return res, true
}

opt_str :: proc(s: string) -> Param {
	if s == "" {
		return nil
	}
	return s
}

row_count :: proc(res: ^PGresult) -> int {
	if res == nil {
		return 0
	}
	return int(PQntuples(res))
}

cell_string :: proc(res: ^PGresult, row, col: int, allocator := context.allocator) -> string {
	if PQgetisnull(res, c.int(row), c.int(col)) != 0 {
		return ""
	}
	return strings.clone(string(PQgetvalue(res, c.int(row), c.int(col))), allocator)
}

cell_i64 :: proc(res: ^PGresult, row, col: int) -> i64 {
	if PQgetisnull(res, c.int(row), c.int(col)) != 0 {
		return 0
	}
	s := string(PQgetvalue(res, c.int(row), c.int(col)))
	v, ok := strconv.parse_i64(s)
	return v if ok else 0
}

cell_i32 :: proc(res: ^PGresult, row, col: int) -> i32 {
	return i32(cell_i64(res, row, col))
}

cell_bool :: proc(res: ^PGresult, row, col: int) -> bool {
	if PQgetisnull(res, c.int(row), c.int(col)) != 0 {
		return false
	}
	s := string(PQgetvalue(res, c.int(row), c.int(col)))
	return s == "t" || s == "true" || s == "1"
}

import json
from urllib.error import HTTPError
from urllib.request import Request, urlopen

import psycopg
from psycopg.rows import dict_row

class Problem(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status

def connect(database):
    return psycopg.connect(host="db", dbname=database, user=database, password=database,
                           row_factory=dict_row)

def http(base, path, method="GET", data=None):
    body = None if data is None else json.dumps(data).encode()
    request = Request(base + path, data=body, method=method,
                      headers={"Content-Type": "application/json"})
    try:
        with urlopen(request, timeout=5) as response:
            return response.status, json.load(response)
    except HTTPError as error:
        return error.code, json.loads(error.read() or b"{}")

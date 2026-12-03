# Copyright (C) 2026 Intel Corporation
#
# SPDX-License-Identifier: Apache-2.0

"""provision.py against a fake PyHSS, which answers as the real one was read to:
APN names are not unique, a duplicate AUC/subscriber/IMS subscriber is a 400, and a lookup of
something that does not exist is an error. Run with: python3 -m unittest discover tests"""

import importlib.util
import json
import os
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer

HERE = os.path.dirname(__file__)
spec = importlib.util.spec_from_file_location("provision", os.path.join(HERE, "..", "ims", "files", "provision", "provision.py"))
provision = importlib.util.module_from_spec(spec)
spec.loader.exec_module(provision)


class Db:
    def __init__(self):
        self.apn, self.auc, self.sub, self.ims = [], {}, {}, {}
        self.lock = threading.Lock()
        self.headers = set()


def handler_for(db):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def send(self, status, body):
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def body(self):
            return json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))

        def do_PUT(self):
            db.headers.add(self.headers.get("Provisioning-Key"))
            b, p = self.body(), self.path
            with db.lock:
                if p == "/apn/":
                    b["apn_id"] = len(db.apn) + 1
                    db.apn.append(b)
                    return self.send(200, b)
                table, key, idk = {"/auc/": (db.auc, "imsi", "auc_id"), "/subscriber/": (db.sub, "imsi", "subscriber_id"),
                                   "/ims_subscriber/": (db.ims, "msisdn", "ims_subscriber_id")}[p]
                if b[key] in table:
                    return self.send(400, {"result": "Failed", "reason": "database integrity error"})
                b[idk] = len(table) + 1
                table[b[key]] = b
                return self.send(200, b)

        def do_GET(self):
            db.headers.add(self.headers.get("Provisioning-Key"))
            p = self.path
            with db.lock:
                if p.startswith("/apn/list"):
                    return self.send(200, db.apn)
                for prefix, table in (("/auc/imsi/", db.auc), ("/subscriber/imsi/", db.sub)):
                    if p.startswith(prefix):
                        row = table.get(p[len(prefix):])
                        return self.send(200, row) if row else self.send(500, {"result": "Failed"})
                if p.startswith("/ims_subscriber/ims_subscriber_imsi/"):
                    imsi = p.rsplit("/", 1)[1]
                    for row in db.ims.values():
                        if row["imsi"] == imsi:
                            return self.send(200, row)
                    return self.send(500, {"result": "Failed"})
            self.send(404, {})

    return H


class ProvisionTest(unittest.TestCase):
    def setUp(self):
        self.db = Db()
        self.server = HTTPServer(("127.0.0.1", 0), handler_for(self.db))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.api = provision.Api(f"http://127.0.0.1:{self.server.server_port}", key="k")
        self.cfg = {
            "imsDomain": "ims.mnc001.mcc001.3gppnetwork.org",
            "apns": [{"name": "internet"}, {"name": "ims"}],
            "defaultApn": "internet",
            "subscribers": [{"imsiStart": "001010100007500", "imsiEnd": "001010100007502", "msisdnStart": "9000000000",
                             "key": "5122250214c33e723a5dd523fc145fc0", "opc": "981d464c7c52eb6e5036234984ad0bcf", "sqn": 5}],
            "workers": 2,
        }
        path = os.path.join(os.environ.get("TMPDIR", "/tmp"), "provision-test.json")
        with open(path, "w") as f:
            json.dump(self.cfg, f)
        os.environ.update(CONFIG=path, PYHSS_URL=self.api.base, PROVISIONING_KEY="k")

    def tearDown(self):
        self.server.shutdown()

    def test_expand(self):
        self.assertEqual(list(provision.expand(self.cfg["subscribers"][0])),
                         [("001010100007500", "9000000000"), ("001010100007501", "9000000001"), ("001010100007502", "9000000002")])
        with self.assertRaises(provision.ProvisionError):
            list(provision.expand({"imsiStart": "5", "imsiEnd": "4", "msisdnStart": "1"}))

    def test_provision_and_rerun(self):
        self.assertEqual(provision.main(), 0)
        self.assertEqual((len(self.db.apn), len(self.db.auc), len(self.db.sub), len(self.db.ims)), (2, 3, 3, 3))
        sub = self.db.sub["001010100007501"]
        self.assertEqual((sub["default_apn"], sub["apn_list"], sub["msisdn"], sub["auc_id"]), (1, "1,2", "9000000001", 2))
        ims = self.db.ims["9000000001"]
        self.assertEqual((ims["msisdn_list"], ims["scscf"], ims["scscf_realm"]),
                         ("[9000000001]", "sip:scscf.ims.mnc001.mcc001.3gppnetwork.org:6060", "ims.mnc001.mcc001.3gppnetwork.org"))
        self.assertEqual(self.db.auc["001010100007500"]["sqn"], 5)
        self.assertEqual(self.db.headers, {"k"})
        # again: nothing new, in particular no second pair of APNs
        self.assertEqual(provision.main(), 0)
        self.assertEqual((len(self.db.apn), len(self.db.auc), len(self.db.sub), len(self.db.ims)), (2, 3, 3, 3))

    def test_completes_a_partial_subscriber(self):
        provision.main()
        del self.db.ims["9000000000"]  # the IMS subscriber of the first IMSI is missing
        self.assertEqual(provision.main(), 0)
        self.assertIn("9000000000", self.db.ims)

    def test_failure_is_reported(self):
        self.db.auc["001010100007501"] = {"imsi": "001010100007501"}  # exists, but has no auc_id to find
        self.assertEqual(provision.main(), 1)


if __name__ == "__main__":
    unittest.main()

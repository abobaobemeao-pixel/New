import base64
import hashlib
import json
import struct
import unittest
from campus_usb import key, newest, plan, verify

def sample(date=1.0, data=b"%PDF-1.7\nexample", kind="annotated"):
    digest = hashlib.sha256(data).hexdigest()
    doc = "a"*64
    name = f"{doc}-{kind}-pdf-{struct.pack('>d', date).hex()}-{digest}.json"
    blob = json.dumps({"documentID":doc, "title":"lecture", "version":{"digest":digest,"kind":kind,"ext":"pdf","date":date,"device":"iPad"}, "data":base64.b64encode(data).decode()}).encode()
    return name, blob

class MergeTests(unittest.TestCase):
    def test_latest_and_identical(self):
        old,_=sample(1)
        new,_=sample(2,b"%PDF-1.7\nnew")
        l=newest([("outbox",old)])
        r=newest([("outbox",new)])
        self.assertEqual(plan(l,r),([r[next(iter(r))]],[]))
        self.assertEqual(plan(r,r),([],[]))
        self.assertEqual(newest([("outbox",old),("inbox",new)]),r | {next(iter(r)): (next(iter(r.values()))[0],"inbox",new)})
    def test_both_directions(self):
        original,_=sample(1,kind="original")
        note,_=sample(2)
        l=newest([("outbox",original)])
        r=newest([("outbox",note)])
        pull,push=plan(l,r)
        self.assertEqual(pull[0][2],note)
        self.assertEqual(push[0][2],original)
    def test_integrity(self):
        name,blob=sample()
        verify(name,blob)
        with self.assertRaises(ValueError):
            verify(name,blob.replace(b"ZXhhbXBsZQ==",b"YWJjZA==") if False else json.dumps({**json.loads(blob),"data":"YQ=="}).encode())
        self.assertIsNone(key("../"+name))
    def test_tie(self):
        a,_=sample(2,b"%PDF-1.7\na")
        b,_=sample(2,b"%PDF-1.7\nb")
        self.assertEqual(newest([("outbox",a),("inbox",b)])[next(iter(newest([("outbox",a)])))][2],max(a,b))

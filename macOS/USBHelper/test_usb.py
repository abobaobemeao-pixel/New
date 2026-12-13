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
        self.assertEqual(next(iter(newest([("outbox",old),("inbox",new)]).values()))[1:],("inbox",new))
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
            verify(name,json.dumps({**json.loads(blob),"data":"YQ=="}).encode())
        self.assertIsNone(key("../"+name))
    def test_tie(self):
        a,_=sample(2,b"%PDF-1.7\na")
        b,_=sample(2,b"%PDF-1.7\nb")
        self.assertEqual(newest([("outbox",a),("inbox",b)])[next(iter(newest([("outbox",a)])))][2],max(a,b))

    def test_progress_unread_wins(self):
        def mark(stamp, data):
            digest = hashlib.sha256(data).hexdigest()
            doc = "b"*64
            name = f"{doc}-progress-json-{struct.pack('>d', stamp).hex()}-{digest}.json"
            blob = json.dumps({"documentID":doc, "title":"Reading progress", "version":{"digest":digest,"kind":"progress","ext":"json","date":stamp,"device":"CampusStream"},"data":base64.b64encode(data).decode()}).encode()
            return name, blob
        old, old_blob = mark(1, b"external:1")
        new, new_blob = mark(2, b"external:0")
        verify(old, old_blob)
        verify(new, new_blob)
        left = newest([("outbox", old)])
        right = newest([("outbox", new)])
        pull, push = plan(left, right)
        self.assertEqual(pull[0][2], new)
        self.assertEqual(push, [])
        self.assertEqual(plan(right, right), ([], []))
        bad, blob = mark(3, b"external:2")
        with self.assertRaises(ValueError):
            verify(bad, blob)

    def test_personal_folder_exchange(self):
        fid = "12345678-1234-1234-1234-123456789abc"
        doc = hashlib.sha256(("campus-folder-v1|" + fid).encode()).hexdigest()
        f = {"id":fid,"courseID":"/course/view.php?id=42","title":"My notes","date":2.0}
        data = json.dumps(f).encode()
        digest = hashlib.sha256(data).hexdigest()
        name = f"{doc}-folder-json-{struct.pack('>d',2.0).hex()}-{digest}.json"
        blob = json.dumps({"documentID":doc,"title":"Personal folder","version":{"digest":digest,"kind":"folder","ext":"json","date":2.0,"device":"CampusStream"},"data":base64.b64encode(data).decode()}).encode()
        verify(name,blob)
        self.assertEqual(plan({},newest([("outbox",name)]))[0][0][2],name)
        with self.assertRaises(ValueError):
            verify(name,blob.replace(b"My notes",b"Wrong") if b"My notes" in blob else blob.replace(digest.encode(),b"0"*64))

    def test_lecture_note_sync(self):
        def note(date, text, doc="c"*64, payload_id=None):
            data = json.dumps({"id": payload_id or doc, "date": date, "text": text}, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
            digest = hashlib.sha256(data).hexdigest()
            name = f"{doc}-lecturenote-json-{struct.pack('>d', date).hex()}-{digest}.json"
            blob = json.dumps({"documentID":doc, "title":"Lecture text note", "version":{"digest":digest,"kind":"lecturenote","ext":"json","date":date,"device":"CampusStream"},"data":base64.b64encode(data).decode()}).encode()
            return name, blob
        old, old_blob = note(1.0, "Notes on the gradient")
        new, new_blob = note(2.0, "Notizen — ∇L")
        empty, empty_blob = note(3.0, "")
        for name, blob in [(old, old_blob), (new, new_blob), (empty, empty_blob)]:
            verify(name, blob)
        left = newest([("outbox", old)])
        right = newest([("outbox", new)])
        pull, push = plan(left, right)
        self.assertEqual(pull[0][2], new)
        self.assertFalse(push)
        pull, push = plan(newest([("outbox", empty)]), right)
        self.assertFalse(pull)
        self.assertEqual(push[0][2], empty)
        bad, bad_blob = note(4.0, "wrong identity", payload_id="d"*64)
        with self.assertRaises(ValueError):
            verify(bad, bad_blob)
        bad, bad_blob = note(4.0, "x" * 1_048_577)
        with self.assertRaises(ValueError):
            verify(bad, bad_blob)

    def test_bookmarks_merge_and_removal(self):
        def bookmark(item, date, active, category="watch", account="a"*64, mismatch=False):
            doc = hashlib.sha256(f"campus-bookmark-v1|{account}|{category}|{item}".encode()).hexdigest()
            value = {"id":doc, "account":account, "category":category, "itemID":item,
                     "date":date, "active":active}
            if active:
                if category == "course":
                    value["course"] = {"id":item, "name":"Course", "slug":"course", "streams":[]}
                else:
                    value["video"] = {"lecture":{"id":item + int(mismatch)}, "courseName":"Course", "courseSlug":"course"}
            data = json.dumps(value, sort_keys=True, separators=(",",":")).encode()
            digest = hashlib.sha256(data).hexdigest()
            name = f"{doc}-bookmark-json-{struct.pack('>d',date).hex()}-{digest}.json"
            blob = json.dumps({"documentID":doc,"title":"Lecture bookmark","version":{"digest":digest,"kind":"bookmark","ext":"json","date":date,"device":"CampusStream"},"data":base64.b64encode(data).decode()}).encode()
            return name, blob
        old, old_blob = bookmark(1, 0.0, True)
        removed, removed_blob = bookmark(1, 3.0, False)
        other, other_blob = bookmark(2, 2.0, True)
        pinned, pinned_blob = bookmark(1, 2.0, True, "lecture")
        course, course_blob = bookmark(3, 2.0, True, "course")
        for name, blob in [(old,old_blob),(removed,removed_blob),(other,other_blob),(pinned,pinned_blob),(course,course_blob)]:
            verify(name,blob)
        left = newest([("outbox",removed),("outbox",other)])
        right = newest([("outbox",old),("outbox",pinned),("outbox",course)])
        pull,push = plan(left,right)
        self.assertEqual({x[2] for x in pull},{pinned,course})
        self.assertEqual({x[2] for x in push},{removed,other})
        self.assertEqual(plan(newest([("outbox",removed)]),newest([("outbox",old)]))[1][0][2],removed)
        bad, blob = bookmark(4,4.0,True,mismatch=True)
        with self.assertRaises(ValueError):
            verify(bad,blob)

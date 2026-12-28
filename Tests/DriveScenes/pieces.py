"""Judges the pieces of video that saved-times lists. Times are made up, nothing here touches a Mac."""

TOLERANCE = 500.0


def piece(row):
    kind, start, end, count, first, last, page = row[1:8]
    count = int(count)
    if count == 0:
        state = "unread"
    elif float(first) < -TOLERANCE or float(last) > TOLERANCE:
        state = "off"
    else:
        state = "read"
    return {"state": state, "kind": kind, "start": float(start), "end": float(end), "pictures": count, "first": first, "last": last, "page": page}


def pieces(rows):
    return [piece(row) for row in rows if row[0] == "VIDEO"]


def unclear(found):
    return sum(one["state"] != "read" for one in found)


def closed_pictures(rows):
    return [{"kind": row[1], "at": float(row[2]), "from_start": row[4], "file": row[5], "error": row[6]} for row in rows if row[0] == "COLOR" and row[3] == "closed"]

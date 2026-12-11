package mirror

import (
	"database/sql"
	"fmt"
	"time"

	"mailbox/internal/pickup"
)

// PickupRef is one Placement the Daemon has taken a code out of, and when the
// mail arrived. The arrival instant is the whole state: the expiry is derived
// from it rather than written down, so changing the configured window applies
// to mail already flagged instead of only to the next one.
type PickupRef struct {
	Folder       string
	UID          uint32
	MessageID    int64
	Subject      string
	InternalDate time.Time
}

// Pickups is every placement carrying the pickup keyword, oldest first.
//
// ponytail: a LIKE over the flags column, no index. A Pickup lives about
// fifteen minutes and there are a handful a day, so this scans a few rows out
// of a few thousand once a minute. If it ever needs to be a real query it wants
// the bubble_at treatment, a projected column written wherever flags are
// (ADR-0023), but a column would be four times the code for no measurable
// difference at this size.
func (m *Mirror) Pickups(account string) ([]PickupRef, error) {
	rows, err := m.db.Query(`
		SELECT p.folder, p.uid, p.message_id, m.subject, p.internaldate, m.date
		  FROM placements p JOIN messages m ON m.id = p.message_id
		 WHERE p.account = ? AND instr(' ' || p.flags || ' ', ' ' || ? || ' ') > 0
		 ORDER BY COALESCE(p.internaldate, m.date)`, account, pickup.Keyword)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []PickupRef
	for rows.Next() {
		var r PickupRef
		var internal, date sql.NullString
		if err := rows.Scan(&r.Folder, &r.UID, &r.MessageID, &r.Subject, &internal, &date); err != nil {
			return nil, err
		}
		// The server's own instant, falling back to the Date: header. A value
		// that will not parse is an error rather than the zero time: a zero
		// InternalDate means "no instant" to binExpiredPickups, which moves the
		// mail to Trash, so swallowing the parse would bin a real mail.
		if internal.Valid {
			r.InternalDate, err = time.Parse(time.RFC3339, internal.String)
			if err != nil {
				return nil, fmt.Errorf("pickup %s/%d: internaldate %q: %w", r.Folder, r.UID, internal.String, err)
			}
		}
		if r.InternalDate.IsZero() && date.Valid {
			r.InternalDate, err = time.Parse(time.RFC3339, date.String)
			if err != nil {
				return nil, fmt.Errorf("pickup %s/%d: date %q: %w", r.Folder, r.UID, date.String, err)
			}
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

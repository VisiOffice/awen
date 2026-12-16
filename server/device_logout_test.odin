package server

import "core:testing"

// Back-channel logout from Accounts must end desktop and mobile device tokens minted
// from the same sign-in, not only browser sessions.
@(test)
test_backchannel_logout_ends_device_tokens :: proc(t: ^testing.T) {
	s: Store
	testing.expect_value(t, store_init(&s), "")
	defer store_destroy(&s)

	iss :: "https://accounts.example.test"
	ann, aerr := store_upsert_user(&s, iss, "sub_ann", "ann@example.test", "Ann", "{}")
	testing.expect_value(t, aerr, "")
	bob, berr := store_upsert_user(&s, iss, "sub_bob", "bob@example.test", "Bob", "{}")
	testing.expect_value(t, berr, "")

	mint :: proc(t: ^testing.T, s: ^Store, user_id, sid: string) -> (raw: string, id: string) {
		code, cerr := store_create_native_code(s, user_id, sid, "awen://auth/callback")
		testing.expect_value(t, cerr, "")
		tok, dt, _, xerr := store_exchange_native_code(s, code, "desktop", "test")
		testing.expect_value(t, xerr, "")
		return tok, dt.id
	}
	ann_a, ann_a_id := mint(t, &s, ann.id, "sid_ann_1")
	ann_b, _ := mint(t, &s, ann.id, "sid_ann_2")
	bob_a, _ := mint(t, &s, bob.id, "sid_bob_1")

	// Logout naming one sign-in ends only the token from that sign-in.
	ended, err := store_end_sessions(&s, iss, "sub_ann", "sid_ann_1")
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(ended), 1)
	testing.expect_value(t, ended[0], ann_a_id)
	_, _, ok_a := store_authenticate_device_token(&s, ann_a)
	_, _, ok_b := store_authenticate_device_token(&s, ann_b)
	testing.expect(t, !ok_a, "token from the ended sign-in must stop working")
	testing.expect(t, ok_b, "token from another sign-in keeps working")

	// Logout with only a subject ends every token of that person, and nobody else's.
	ended, err = store_end_sessions(&s, iss, "sub_ann", "")
	testing.expect_value(t, err, "")
	_, _, ok_b = store_authenticate_device_token(&s, ann_b)
	_, _, ok_bob := store_authenticate_device_token(&s, bob_a)
	testing.expect(t, !ok_b, "subject logout ends all of that person's tokens")
	testing.expect(t, ok_bob, "other people's tokens are untouched")

	// A different issuer's logout never matches (both subject-only and sid-only).
	ended, err = store_end_sessions(&s, "https://other.example.test", "sub_bob", "")
	testing.expect_value(t, len(ended), 0)
	ended, err = store_end_sessions(&s, "https://other.example.test", "", "sid_bob_1")
	testing.expect_value(t, len(ended), 0)
	_, _, ok_bob = store_authenticate_device_token(&s, bob_a)
	testing.expect(t, ok_bob)

	// A client signing itself out revokes just its own token.
	_, bob_dt, _ := store_authenticate_device_token(&s, bob_a)
	testing.expect(t, store_revoke_device_token(&s, bob_dt.id))
	_, _, ok_bob = store_authenticate_device_token(&s, bob_a)
	testing.expect(t, !ok_bob)
	testing.expect(t, !store_revoke_device_token(&s, bob_dt.id), "revoking twice reports false")
}

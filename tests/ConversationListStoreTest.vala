/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

private class Entry : Object {
    public int rank;
    public bool hidden = false;

    public Entry (int rank) {
        this.rank = rank;
    }
}

// Follows the store through items_changed only, the way a list view does, so a wrong report shows up
private class Follower : Object {
    public GenericArray<Object> items = new GenericArray<Object> ();
    public uint changes = 0;
    public uint last_position = 0;
    public uint last_removed = 0;
    public uint last_added = 0;

    public Follower (Mail.ConversationListStore store) {
        store.items_changed.connect ((position, removed, added) => {
            changes++;
            last_position = position;
            last_removed = removed;
            last_added = added;

            for (uint i = 0; i < removed; i++) {
                items.remove_index (position);
            }

            for (uint i = 0; i < added; i++) {
                items.insert ((int) (position + i), store.get_item (position + i));
            }
        });
    }

    public void check (Mail.ConversationListStore store, int[] ranks) {
        assert (store.get_n_items () == ranks.length);
        assert (items.length == ranks.length);
        for (int i = 0; i < ranks.length; i++) {
            assert (((Entry) store.get_item (i)).rank == ranks[i]);
            assert (items[i] == store.get_item (i));
        }
        assert (store.get_item (ranks.length) == null);
    }
}

private static int by_rank (Object a, Object b) {
    return ((Entry) a).rank - ((Entry) b).rank;
}

private static bool is_shown (Object item) {
    return !((Entry) item).hidden;
}

private Mail.ConversationListStore new_store (Entry[] entries) {
    var store = new Mail.ConversationListStore ();
    store.set_filter_func (is_shown);
    foreach (var entry in entries) {
        store.insert_sorted (entry, by_rank);
    }
    return store;
}

private void test_sorted_and_listed_on_update () {
    var store = new_store ({ new Entry (3), new Entry (1), new Entry (2) });
    var follower = new Follower (store);
    assert (store.get_n_items () == 0);

    store.update ();
    follower.check (store, { 1, 2, 3 });
    assert (follower.changes == 1);

    // Nothing new, nothing said
    store.update ();
    assert (follower.changes == 1);
}

private void test_filter () {
    var entries = new Entry[] { new Entry (1), new Entry (2), new Entry (3), new Entry (4) };
    var store = new_store (entries);
    var follower = new Follower (store);
    store.update ();

    entries[1].hidden = true;
    store.update ();
    follower.check (store, { 1, 3, 4 });
    assert (follower.last_position == 1 && follower.last_removed == 1 && follower.last_added == 0);
    assert (store.get_index_of (entries[1]) == -1);
    assert (store.get_index_of (entries[2]) == 1);

    // Taking a move back
    entries[1].hidden = false;
    store.update ();
    follower.check (store, { 1, 2, 3, 4 });
    assert (follower.last_position == 1 && follower.last_removed == 0 && follower.last_added == 1);
}

private void test_replace () {
    var entries = new Entry[] { new Entry (1), new Entry (3), new Entry (5) };
    var store = new_store (entries);
    var follower = new Follower (store);
    store.update ();

    // A conversation that gets a new message is removed and added again, and may move
    store.remove (entries[1]);
    store.insert_sorted (new Entry (0), by_rank);
    store.update ();
    follower.check (store, { 0, 1, 5 });
    assert (follower.last_position == 0 && follower.last_removed == 2 && follower.last_added == 2);
}

private void test_remove () {
    var entries = new Entry[] { new Entry (1), new Entry (2) };
    entries[0].hidden = true;
    var store = new_store (entries);
    var follower = new Follower (store);
    store.update ();

    // A hidden item can be removed, and one that isn't there is ignored
    store.remove (entries[0]);
    store.remove (new Entry (2));
    entries[0].hidden = false;
    store.update ();
    follower.check (store, { 2 });

    store.remove_all ();
    follower.check (store, {});

    store.update ();
    follower.check (store, {});
}

public int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/conversation-list-store/sorted", test_sorted_and_listed_on_update);
    Test.add_func ("/conversation-list-store/filter", test_filter);
    Test.add_func ("/conversation-list-store/replace", test_replace);
    Test.add_func ("/conversation-list-store/remove", test_remove);
    return Test.run ();
}

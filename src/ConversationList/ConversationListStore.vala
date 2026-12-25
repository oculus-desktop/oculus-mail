// -*- Mode: vala; indent-tabs-mode: nil; tab-width: 4 -*-
/*-
 * Copyright (c) 2017 elementary LLC. (https://elementary.io)
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 3 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the
 * Free Software Foundation, Inc., 59 Temple Place - Suite 330,
 * Boston, MA 02111-1307, USA.
 *
 * Authored by: David Hewitt <davidmhewitt@gmail.com>
 */

/**
 * Keeps every item sorted, and lists the ones the filter lets through. What is listed only changes in update () and
 * remove_all (), so call update () after adding, removing or changing items.
 */
public class Mail.ConversationListStore : Object, ListModel {
    public delegate bool RowVisibilityFunc (GLib.Object row);

    private GLib.Sequence<GLib.Object> data = new GLib.Sequence<GLib.Object> ();
    private GenericArray<GLib.Object> shown = new GenericArray<GLib.Object> ();
    private unowned RowVisibilityFunc? filter_func;

    public GLib.Type get_item_type () {
        return typeof (GLib.Object);
    }

    public uint get_n_items () {
        return shown.length;
    }

    public GLib.Object? get_item (uint index) {
        if (index >= shown.length) {
            return null;
        }

        return shown[(int) index];
    }

    public void insert_sorted (GLib.Object item, CompareDataFunc<GLib.Object> compare_func) {
        data.insert_sorted (item, compare_func);
    }

    public void remove (GLib.Object item) {
        for (var iter = data.get_begin_iter (); !iter.is_end (); iter = iter.next ()) {
            if (iter.get () == item) {
                iter.remove ();
                return;
            }
        }
    }

    public void remove_all () {
        data.get_begin_iter ().remove_range (data.get_end_iter ());
        update ();
    }

    public void set_filter_func (RowVisibilityFunc? function) {
        filter_func = function;
    }

    // Works out what is listed now, and says which part of the list changed
    public void update () {
        var next = new GenericArray<GLib.Object> ();
        for (var iter = data.get_begin_iter (); !iter.is_end (); iter = iter.next ()) {
            var item = iter.get ();
            if (filter_func == null || filter_func (item)) {
                next.add (item);
            }
        }

        // What is the same at both ends stays, so the list keeps its place
        int start = 0;
        while (start < shown.length && start < next.length && shown[start] == next[start]) {
            start++;
        }

        int end = 0;
        while (end < shown.length - start && end < next.length - start
               && shown[shown.length - 1 - end] == next[next.length - 1 - end]) {
            end++;
        }

        var removed = shown.length - start - end;
        var added = next.length - start - end;
        shown = next;

        if (removed > 0 || added > 0) {
            items_changed (start, removed, added);
        }
    }

    public int get_index_of (GLib.Object? item) {
        for (int i = 0; i < shown.length; i++) {
            if (shown[i] == item) {
                return i;
            }
        }

        return -1;
    }
}

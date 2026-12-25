/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

/**
 * Turns a question in plain words ("the invoice from last spring") into a search the search entry understands (see
 * SearchQuery). The model only ever sees the question the person typed and today's date: no mail is sent to it, so there is
 * nothing in it that could give it instructions. What it answers is read back through SearchQuery, so only words and the four
 * operators can get through, and the person sees the result in the search entry before anything else happens.
 */
public class Mail.SearchAssistant : Object {
    public const string PROMPT = """You turn a question about someone's email into a search. Answer with one line and nothing else.

The search is plain words, which are looked for in the sender, the subject and the text of each message, followed by any of these:
from:NAME     the sender contains NAME (from:"Anna Lee" if it has spaces)
subject:WORD  the subject contains WORD
after:YYYY-MM-DD   sent after that day
before:YYYY-MM-DD  sent before that day

Use few words, only ones likely to be in the mail, in the language of the question. Work out dates from today's date. Spring is March to May, summer June to August, autumn September to November and winter December to February in the northern hemisphere. Do not explain, do not use quotes except as shown, and do not invent names. If the question is not about finding email, answer with the question's own main words.

Example: today is 2026-12-23, the question is "the invoice from Anna last spring" and the answer is: invoice from:Anna after:2026-02-28 before:2026-06-01""";

    // The longest search the entry will be given
    private const int MAX_LENGTH = 200;

    public static string build_question (string question, DateTime today) {
        return "Today is %s.\nQuestion: %s".printf (today.format ("%Y-%m-%d, %A"), question.strip ());
    }

    // The search to show for a model's answer, or null when there is nothing usable in it. Only the first line counts and
    // it is rebuilt from what SearchQuery understands, so formatting, labels and anything else the model added are dropped.
    public static string? clean_answer (string answer) {
        string line = "";
        foreach (var candidate in answer.split ("\n")) {
            var stripped = candidate.replace ("`", "").strip ();
            if (stripped != "" && !stripped.has_prefix ("```")) {
                line = stripped;
                break;
            }
        }

        foreach (var label in new string[] { "answer:", "search:", "query:" }) {
            if (line.down ().has_prefix (label)) {
                line = line.substring (label.length).strip ();
            }
        }

        var query = SearchQuery.parse (line);
        var search = query.to_string ().strip ();
        if (search == "" || search.length > MAX_LENGTH || search.char_count () > MAX_LENGTH || !search.validate ()) {
            return null;
        }

        // control characters have no place in a search
        for (int i = 0; i < search.length; i++) {
            if ((uint8) search[i] < 0x20 || (uint8) search[i] == 0x7f) {
                return null;
            }
        }
        return search;
    }

    // Asks the model that runs on this computer. Throws what Marble.ModelsClient throws when it is off or missing.
    public static async string? translate (Marble.ModelsClient client, string question, Cancellable? cancellable = null) throws Error {
        var model = yield client.find_chat_model (cancellable);
        var answer = yield client.ask (model, PROMPT, build_question (question, new DateTime.now_local ()), null, cancellable);
        return clean_answer (answer);
    }
}

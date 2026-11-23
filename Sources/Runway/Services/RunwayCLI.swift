extension AgentControl {
    /// The one command every Runway agent acts through. Installed on PATH for
    /// each session the app starts, so an agent discovers it by running it.
    static let runwayCLI = """
        #!/usr/bin/env python3
        \"\"\"runway: what an agent of any rank acts through.

        A flight is an issue. Its crews are that issue's sub-issues. Everything here
        goes straight to GitHub through `gh`, so the board an agent reads is the board
        the team reads.
        \"\"\"
        import argparse
        import datetime
        import json
        import os
        import subprocess
        import sys

        SCHEME = os.environ.get("RUNWAY_URL_SCHEME", "runway")
        RANK = os.environ.get("RUNWAY_RANK", "")
        FLIGHT = os.environ.get("RUNWAY_FLIGHT", "")
        CREW = os.environ.get("RUNWAY_CREW", "")
        REPORTS_TO = os.environ.get("RUNWAY_REPORTS_TO", "")


        def gh(args):
            # Straight to the real gh: runway shows its own writes on the board.
            done = subprocess.run(["gh"] + args, capture_output=True, text=True,
                                  env=dict(os.environ, RUNWAY_GH_DIRECT="1"))
            if done.returncode != 0:
                sys.stderr.write((done.stderr or "gh failed").strip() + "\\n")
                sys.exit(done.returncode)
            return done.stdout


        def graphql(query, **variables):
            args = ["api", "graphql", "-f", "query=" + query]
            for key, value in variables.items():
                flag = "-F" if isinstance(value, int) else "-f"
                args += [flag, "%s=%s" % (key, value)]
            answer = json.loads(gh(args))
            if "errors" in answer:
                sys.exit("runway: " + answer["errors"][0].get("message", "GitHub refused that"))
            return answer["data"]


        def repo_of(args):
            # Always owner/name. A bare "monorepo" is the same repository as
            # "ACME-IO/monorepo", and writing the board under both names is
            # how a priority set from one terminal went missing in the pane.
            repo = getattr(args, "repo", "") or os.environ.get("RUNWAY_REPOSITORY", "")
            if not repo:
                sys.exit("runway: no repository. Pass --repo owner/name.")
            if "/" not in repo:
                owner = os.environ.get("RUNWAY_REPOSITORY", "")
                owner = owner.split("/")[0] if "/" in owner else "ACME-IO"
                repo = "%s/%s" % (owner, repo)
            return repo


        def nudge():
            \"\"\"Tell the app to re-read the board, so the panes move with you.\"\"\"
            subprocess.run(["open", "-g", SCHEME + "://refresh?tab=runway"], capture_output=True)


        FLIGHT_FIELDS = \"\"\"
        number title state url
        subIssuesSummary { total completed }
        subIssues(first: 100) {
          nodes { number title state url repository { nameWithOwner } }
        }
        \"\"\"

        SEARCH_QUERY = \"\"\"
        query($q: String!) {
          search(query: $q, type: ISSUE, first: 60) {
            nodes { ... on Issue { %s parent { number title } } }
          }
        }
        \"\"\" % FLIGHT_FIELDS

        ONE_QUERY = \"\"\"
        query($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) {
            issue(number: $number) { id %s parent { number title } }
          }
        }
        \"\"\" % FLIGHT_FIELDS


        def split(repo):
            owner, _, name = repo.partition("/")
            if not owner or not name:
                sys.exit("runway: a repository reads owner/name, not " + repo)
            return owner, name


        def fetch_one(repo, number):
            owner, name = split(repo)
            issue = graphql(ONE_QUERY, owner=owner, name=name, number=int(number))["repository"]["issue"]
            if issue is None:
                sys.exit("runway: %s has no issue #%s" % (repo, number))
            return issue


        def node_id(repo, number):
            return fetch_one(repo, number)["id"]


        def mark(state):
            return "x" if state == "CLOSED" else " "


        def print_flight(flight, legs=True):
            summary = flight.get("subIssuesSummary") or {}
            total, done = summary.get("total", 0), summary.get("completed", 0)
            crews = " · %d/%d crews landed" % (done, total) if total else ""
            print("[%s] #%-6s %s%s" % (mark(flight["state"]), flight["number"], flight["title"], crews))
            if not legs:
                return
            for leg in (flight.get("subIssues") or {}).get("nodes", []):
                where = (leg.get("repository") or {}).get("nameWithOwner", "")
                suffix = "  (%s)" % where if where and where not in flight.get("url", "") else ""
                print("      [%s] #%-6s %s%s" % (mark(leg["state"]), leg["number"], leg["title"], suffix))


        # MARK: the verbs


        def cmd_whoami(args):
            rank = RANK or "unranked"
            print("You are %s in Runway." % rank)
            if FLIGHT:
                print("Flight: #%s" % FLIGHT)
            if CREW:
                print("Crew: #%s" % CREW)
            if REPORTS_TO:
                print("You report to: %s" % REPORTS_TO)
            repo = os.environ.get("RUNWAY_REPOSITORY", "")
            if repo:
                print("Repository: %s" % repo)
            print("")
            print("A flight is an issue. Its crews are that issue's sub-issues.")
            print("Run `runway help` for what you can do from here.")


        def cmd_list(args):
            repo = repo_of(args)
            query = "repo:%s assignee:@me is:issue state:%s sort:updated-desc" % (repo, args.state)
            found = graphql(SEARCH_QUERY, q=query)["search"]["nodes"]
            flights = [issue for issue in found if issue and not issue.get("parent")]
            # Board order, so a report lists clusters the way the owner arranged
            # them rather than by when GitHub last touched them.
            entry = read_board().get(repo, {})
            order = entry.get("order", [])
            priority = entry.get("priority", {})
            place = {number: index for index, number in enumerate(order)}
            flights.sort(key=lambda f: (place.get(f["number"], -1), -f["number"]))
            for flight in flights:
                flight["priority"] = priority.get(str(flight["number"]))
            if args.json:
                print(json.dumps(flights, indent=2))
                return
            if not flights:
                print("No %s flights assigned to you in %s." % (args.state, repo))
                return
            for flight in flights:
                print_flight(flight)


        def cmd_show(args):
            if not args.number:
                sys.exit("runway: which flight? Pass a name or a number.")
            repo = repo_of(args)
            flight = fetch_one(repo, resolve_flight(repo, args.number))
            if args.json:
                print(json.dumps(flight, indent=2))
                return
            print_flight(flight)
            if flight.get("parent"):
                print("      part of #%s %s" % (flight["parent"]["number"], flight["parent"]["title"]))


        def create_issue(repo, title, body):
            url = gh(["issue", "create", "--repo", repo, "--title", title,
                      "--body", body or "", "--assignee", "@me"]).strip()
            number = url.rstrip("/").split("/")[-1]
            show_state(repo, number, create={"title": title, "url": url, "body": body or ""})
            return int(number), url


        def assign_me(repo, number):
            # Runway only lists issues assigned to you, so a flight nobody owns
            # is invisible in the left pane.
            gh(["issue", "edit", str(number), "--repo", repo, "--add-assignee", "@me"])


        def adopt(repo, parent_number, child_number, title=None):
            mutation = \"\"\"
            mutation($parent: ID!, $child: ID!) {
              addSubIssue(input: {issueId: $parent, subIssueId: $child}) {
                issue { number }
              }
            }
            \"\"\"
            graphql(mutation, parent=node_id(repo, parent_number), child=node_id(repo, child_number))
            show_state(repo, child_number, parent=int(str(parent_number).lstrip("#")))
            show_state(repo, parent_number, addLegs=[leg_of(repo, child_number, title)])


        def set_priority(repo, number, level):
            board = read_board()
            entry = board.get(repo, {})
            priority = entry.get("priority", {})
            priority[str(number)] = int(level)
            entry["priority"] = priority
            board[repo] = entry
            write_board(board)
            note("priority_set", issue=int(number), repository=repo, priority=int(level))


        def last_user_words():
            \"\"\"What the user last typed into this seat, read from Claude's own
            transcript. Messages from other sessions and tool results are
            not the user.\"\"\"
            import glob
            try:
                with open(os.environ.get("RUNWAY_SESSION_FILE", "")) as handle:
                    session = json.load(handle).get("sessionId", "")
            except Exception:
                return ""
            if not session:
                return ""
            paths = glob.glob(os.path.expanduser("~/.claude/projects/*/%s.jsonl" % session))
            if not paths:
                return ""
            try:
                with open(paths[0]) as handle:
                    lines = handle.readlines()[-400:]
            except Exception:
                return ""
            for line in reversed(lines):
                try:
                    entry = json.loads(line)
                except Exception:
                    continue
                if entry.get("type") != "user" or entry.get("isMeta"):
                    continue
                content = (entry.get("message") or {}).get("content")
                if isinstance(content, list):
                    texts = [part.get("text", "") for part in content
                             if isinstance(part, dict) and part.get("type") == "text"]
                    if not texts:
                        continue  # a tool result
                    content = " ".join(texts)
                if not isinstance(content, str):
                    continue
                if "Message from @" in content[:200] or "<task-notification>" in content:
                    continue
                return content
            return ""


        def require_yes(kind, title, where=""):
            \"\"\"A new issue is filed only with the user's yes. His own /ticket,
            "file it" or a yes just before counts; otherwise Runway asks him
            in a dialog, and a no stops the command.\"\"\"
            import re
            words = last_user_words().lower()
            if re.search(r"/ticket|\\b(yes|yep|yeah|ya|iya|ok|okay|sure|go|go ahead|file it|ticket it|do it|lgtm)\\b", words):
                return
            who = os.environ.get("RUNWAY_SESSION_NAME") or os.environ.get("RUNWAY_AGENT_NAME") or "An agent"
            text = '%s wants to file a new %s%s:\\n\\n"%s"' % (who, kind, where, title)
            script = (
                'display dialog %s with title "Runway: file a new issue?" '
                'buttons {"Don\\'t file", "File it"} default button "File it" '
                'cancel button "Don\\'t file" giving up after 900'
            ) % json.dumps(text)
            done = subprocess.run(["osascript", "-e", script], capture_output=True, text=True)
            if done.returncode == 0 and "File it" in done.stdout and "gave up:true" not in done.stdout:
                return
            sys.exit(
                "runway: not filed. the owner did not approve a new issue. Propose it to him "
                "in one line (title, and why it needs its own ticket) and file it only "
                "after he says yes."
            )


        def cmd_flight_create(args):
            repo = repo_of(args)
            # A flight is never filed without its class: one created with no
            # priority sat at the bottom of a priority-sorted board, unseen.
            level = str(args.priority or "").lower().lstrip("p")
            if level not in ("1", "2", "3", "4", "5"):
                sys.exit(
                    "runway: a new flight needs --priority 1 to 5:\\n"
                    "  P1 pushing now: near deadline, someone is waiting. ASAP.\\n"
                    "  P2 soon: deadline approaching. The day-to-day work.\\n"
                    "  P3 on the side: no clear deadline, but important.\\n"
                    "  P4 background: no deadline, not important. Nice to have.\\n"
                    "  P5 long haul: can sit, but not be forgotten."
                )
            require_yes("flight", args.title)
            number, url = create_issue(repo, args.title, args.body)
            set_priority(repo, number, level)
            note("flight_created", issue=number, title=args.title, repository=repo)
            print("Flight #%d (P%s): %s" % (number, level, url))
            for title in args.crew or []:
                crew_number, crew_url = create_issue(repo, title, "")
                adopt(repo, number, crew_number, title)
                print("  crew #%d %s" % (crew_number, title))
            for existing in args.adopt or []:
                adopt(repo, number, existing)
                print("  crew #%s adopted" % existing)
            nudge()


        def cmd_crew_add(args):
            repo = repo_of(args)
            flight = args.flight or FLIGHT
            if not flight:
                sys.exit("runway: which flight? Pass --flight <number>.")
            require_yes("crew", args.title, " on flight #%s" % flight)
            number, url = create_issue(repo, args.title, args.body)
            adopt(repo, flight, number, args.title)
            assign_me(repo, flight)
            print("Crew #%d on flight #%s: %s" % (number, flight, url))
            nudge()


        def cmd_crew_adopt(args):
            repo = repo_of(args)
            flight = args.flight or FLIGHT
            if not flight:
                sys.exit("runway: which flight? Pass --flight <number>.")
            adopt(repo, flight, args.issue)
            assign_me(repo, flight)
            note("crew_adopted", issue=int(str(args.issue).lstrip("#")), flight=int(flight), repository=repo)
            print("Crew #%s joins flight #%s" % (args.issue, flight))
            nudge()


        ACTIVITY = os.path.join(
            os.path.dirname(os.path.dirname(os.path.realpath(__file__))),
            "activity.jsonl",
        )


        def note(action, **fields):
            # The same line the app writes, from the other side. A report
            # reads one file, whoever moved the work.
            fields["action"] = action
            fields["at"] = (
                datetime.datetime.now(datetime.timezone.utc)
                .replace(microsecond=0)
                .isoformat()
                .replace("+00:00", "Z")
            )
            fields["schema"] = 2
            try:
                with open(ACTIVITY, "a") as handle:
                    handle.write(json.dumps(fields, sort_keys=True) + "\\n")
            except Exception:
                pass


        READY = os.path.join(
            os.path.dirname(os.path.dirname(os.path.realpath(__file__))),
            "ready",
        )
        DECK = os.path.join(
            os.path.dirname(os.path.dirname(os.path.realpath(__file__))),
            "crew-deck.json",
        )


        def read_deck():
            try:
                with open(DECK) as handle:
                    return set(json.load(handle).get("up", []))
            except Exception:
                return set()


        def write_deck(seats):
            with open(DECK, "w") as handle:
                json.dump({"up": sorted(seats)}, handle, indent=2)


        def cmd_crew_up(args):
            # Standing a crew up is the same act whoever does it: the pane and
            # the agents share one deck file.
            repo = repo_of(args)
            args.issue = resolve_flight(repo, args.issue)
            number = int(str(args.issue).lstrip("#"))
            seat = "%s#%s" % (repo, number)
            ready = os.path.join(READY, "crew-%d" % number)
            seats = read_deck()
            if seat not in seats:
                # A marker from its last session would read as ready at once.
                try:
                    os.remove(ready)
                except OSError:
                    pass
                seats.add(seat)
                write_deck(seats)
                note("crew_up", issue=number, repository=repo)
                nudge()
            if getattr(args, "no_wait", False):
                print("Crew #%s is starting" % number)
                return
            # Wait for its session to open, so it can be briefed straight
            # away: the app starts crews one at a time, and a pilot that
            # guessed with sleep left them sitting unbriefed.
            import time
            deadline = time.time() + 180
            while time.time() < deadline:
                try:
                    with open(ready) as handle:
                        name = handle.read().strip()
                    time.sleep(2)  # let it finish registering its name
                    print("Crew #%s is up and ready: message %s now" % (number, name or "it"))
                    return
                except OSError:
                    time.sleep(1)
            print("Crew #%s is up but its session has not opened after 3 minutes. "
                  "Run `runway crew up %s` again to keep waiting." % (number, number))


        def cmd_crew_down(args):
            repo = repo_of(args)
            args.issue = resolve_flight(repo, args.issue)
            seats = read_deck()
            seats.discard("%s#%s" % (repo, args.issue))
            write_deck(seats)
            note("crew_down", issue=int(str(args.issue).lstrip("#")), repository=repo)
            print("Crew #%s stood down" % args.issue)
            nudge()


        PILOT_DECK = os.path.join(
            os.path.dirname(os.path.dirname(os.path.realpath(__file__))),
            "pilot-deck.json",
        )


        def read_pilot_deck():
            try:
                with open(PILOT_DECK) as handle:
                    return set(json.load(handle).get("up", []))
            except Exception:
                return set()


        def write_pilot_deck(seats):
            with open(PILOT_DECK, "w") as handle:
                json.dump({"up": sorted(seats)}, handle, indent=2)


        def cmd_pilot_up(args):
            # A pilot's seats used to live only while its flight was the one on
            # screen, so the only way to start seven of them was to click seven
            # cards. The deck holds them up instead, whoever writes it.
            repo = repo_of(args)
            args.issue = resolve_flight(repo, args.issue)
            seats = read_pilot_deck()
            seats.add("%s#%s" % (repo, args.issue))
            write_pilot_deck(seats)
            note("pilot_up", issue=int(str(args.issue).lstrip("#")), repository=repo)
            print("Pilot of #%s is up" % args.issue)
            nudge()


        def cmd_pilot_down(args):
            repo = repo_of(args)
            args.issue = resolve_flight(repo, args.issue)
            seats = read_pilot_deck()
            seats.discard("%s#%s" % (repo, args.issue))
            write_pilot_deck(seats)
            note("pilot_down", issue=int(str(args.issue).lstrip("#")), repository=repo)
            print("Pilot of #%s stood down" % args.issue)
            nudge()


        def cmd_pilot_list(args):
            repo = repo_of(args)
            prefix = "%s#" % repo
            held = sorted(
                int(seat[len(prefix):])
                for seat in read_pilot_deck()
                if seat.startswith(prefix)
            )
            if not held:
                print("No pilot is being held up. `runway pilot up <flight>` starts one.")
                return
            for number in held:
                print("#%s" % number)


        BOARD = os.path.join(
            os.path.dirname(os.path.dirname(os.path.realpath(__file__))),
            "board.json",
        )


        def read_board():
            try:
                with open(BOARD) as handle:
                    return json.load(handle)
            except Exception:
                return {}


        def write_board(board):
            with open(BOARD, "w") as handle:
                json.dump(board, handle, indent=2)


        def flights_of(repo):
            query = "repo:%s assignee:@me is:issue state:open sort:updated-desc" % repo
            found = graphql(SEARCH_QUERY, q=query)["search"]["nodes"]
            return [issue for issue in found if issue and not issue.get("parent")]


        def resolve_flight(repo, said):
            # A flight has a name, and the name is what the owner says: "stripe",
            # "saffran", "tap to pay". Making an agent look the number up
            # first is three commands where there should be one.
            said = str(said).strip()
            if said.lstrip("#").isdigit():
                return int(said.lstrip("#"))
            wanted = said.lower().replace("&", "and")

            def tidy(title):
                return title.lower().replace("&", "and")

            flights = flights_of(repo)
            exact = [f for f in flights if tidy(f["title"]) == wanted]
            starts = [f for f in flights if tidy(f["title"]).startswith(wanted)]
            loose = [f for f in flights if wanted in tidy(f["title"])]
            for found in (exact, starts, loose):
                if len(found) == 1:
                    return found[0]["number"]
            candidates = exact or starts or loose
            if not candidates:
                sys.exit("runway: no flight called %r in %s" % (said, repo))
            sys.exit(
                "runway: %r matches %s"
                % (said, ", ".join("#%s %s" % (f["number"], f["title"]) for f in candidates))
            )


        def cmd_order(args):
            # The board's order is the owner's own, so an agent only ever rewrites
            # it wholesale: either the numbers given, or a sort it can explain.
            repo = repo_of(args)
            board = read_board()
            entry = board.get(repo, {})
            if args.numbers:
                order = [int(n.lstrip("#")) for n in args.numbers]
            else:
                flights = flights_of(repo)
                priority = entry.get("priority", {})
                if args.by == "priority":
                    flights.sort(
                        key=lambda f: (priority.get(str(f["number"]), 9), -f["number"])
                    )
                elif args.by == "title":
                    flights.sort(key=lambda f: f["title"].lower())
                elif args.by == "newest":
                    flights.sort(key=lambda f: -f["number"])
                elif args.by == "oldest":
                    flights.sort(key=lambda f: f["number"])
                else:
                    sys.exit("runway: sort by priority, title, newest or oldest")
                order = [f["number"] for f in flights]
            entry["order"] = order
            board[repo] = entry
            write_board(board)
            note("order_changed", repository=repo, order=order, by=args.by or "given")
            print("Board order set, %d flights" % len(order))
            for number in order:
                print("  #%s" % number)
            nudge()


        def looks_like_level(said):
            said = str(said).strip().lower()
            if said in ("none", "clear", "-"):
                return True
            bare = said.lstrip("p")
            return bare.isdigit() and 1 <= int(bare) <= 5


        def cmd_priority(args):
            # Both ways round, because both are natural to say:
            #   runway priority stripe 2
            #   runway priority p2 stripe saffran harbor
            repo = repo_of(args)
            words = [args.issue] + list(args.rest)
            if looks_like_level(words[0]) and len(words) > 1:
                said, names = str(words[0]).lower(), words[1:]
            else:
                said, names = str(words[-1]).lower(), words[:-1]
            if not looks_like_level(said) or not names:
                sys.exit("runway: say a flight and a level, e.g. runway priority stripe 2")

            board = read_board()
            entry = board.get(repo, {})
            priority = entry.get("priority", {})
            for name in names:
                number = str(resolve_flight(repo, name))
                if said in ("none", "clear", "-"):
                    priority.pop(number, None)
                    print("#%s has no priority" % number)
                else:
                    priority[number] = int(said.lstrip("p"))
                    print("#%s is P%d" % (number, priority[number]))
                note("priority_set", issue=int(number), repository=repo,
                     priority=priority.get(number))
            entry["priority"] = priority
            board[repo] = entry
            write_board(board)
            nudge()


        def cmd_crew_order(args):
            # The order crews sit in under their flight is the order they
            # fly in. GitHub keeps it, and this is how a pilot sets it.
            repo = repo_of(args)
            flight = args.flight or FLIGHT
            if not flight:
                sys.exit("runway: which flight? Pass --flight <number>.")
            parent = node_id(repo, flight)
            mutation = \"\"\"
            mutation($parent: ID!, $child: ID!, $after: ID) {
              reprioritizeSubIssue(input: {issueId: $parent, subIssueId: $child, afterId: $after}) {
                issue { number }
              }
            }
            \"\"\"
            after = None
            for issue in args.issues:
                child = node_id(repo, int(str(issue).lstrip("#")))
                graphql(mutation, parent=parent, child=child, after=after)
                after = child
            show_state(repo, flight, legOrder=[int(str(i).lstrip("#")) for i in args.issues])
            print("Flight #%s crews reordered, %d named" % (flight, len(args.issues)))
            nudge()


        def cmd_crew_release(args):
            repo = repo_of(args)
            flight = args.flight or FLIGHT
            if not flight:
                sys.exit("runway: which flight? Pass --flight <number>.")
            # A released issue still assigned to the user turns up on his
            # board as a flight of its own. That is almost never meant: a
            # handover keeps the crew on the flight. So releasing takes a
            # stated reason that the work is not this flight's.
            if not getattr(args, "not_this_flight", False):
                sys.exit(
                    "runway: not released. A crew handed to a teammate stays on the flight:\\n"
                    "  runway progress needs <transit> \\"<who> has it\\"\\n"
                    "Release only work that does not belong to this flight at all:\\n"
                    "  runway crew release %s --not-this-flight" % args.issue
                )
            mutation = \"\"\"
            mutation($parent: ID!, $child: ID!) {
              removeSubIssue(input: {issueId: $parent, subIssueId: $child}) {
                issue { number }
              }
            }
            \"\"\"
            graphql(mutation, parent=node_id(repo, flight), child=node_id(repo, args.issue))
            show_state(repo, args.issue, parent=0)
            show_state(repo, flight, removeLegs=[int(str(args.issue).lstrip("#"))])
            print("Crew #%s leaves flight #%s" % (args.issue, flight))
            nudge()


        PROGRESS_HEADING = "## Progress"


        def issue_body(repo, number):
            return gh(["issue", "view", str(number), "--repo", repo, "--json", "body", "--jq", ".body"])


        PENDING = os.path.join(
            os.path.dirname(os.path.dirname(os.path.realpath(__file__))),
            "pending-bodies",
        )


        def show_now(repo, number, body):
            # The board shows this text at once, before GitHub echoes it.
            try:
                os.makedirs(PENDING, exist_ok=True)
                name = "%s__%s.md" % (repo.lower().replace("/", "__"), str(number).lstrip("#"))
                target = os.path.join(PENDING, name)
                with open(target + ".tmp", "w") as handle:
                    handle.write(body)
                os.replace(target + ".tmp", target)
            except Exception:
                pass


        def write_body(repo, number, body):
            import tempfile
            show_now(repo, number, body)
            with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as handle:
                handle.write(body)
                path = handle.name
            gh(["issue", "edit", str(number), "--repo", repo, "--body-file", path])
            os.unlink(path)


        STATES = os.path.join(
            os.path.dirname(os.path.dirname(os.path.realpath(__file__))),
            "pending-states",
        )


        def show_state(repo, number, **patch):
            # What a write just changed (open or closed, whose crew it is,
            # which crews a flight has and in what order), shown on the board
            # at once. GitHub's own reads lag the write by up to a minute, so
            # without this a closed flight stayed teal long after it landed.
            # The app lets go of it once GitHub agrees.
            try:
                os.makedirs(STATES, exist_ok=True)
                name = "%s__%s.json" % (repo.lower().replace("/", "__"), str(number).lstrip("#"))
                target = os.path.join(STATES, name)
                current = {}
                if os.path.exists(target):
                    try:
                        with open(target) as handle:
                            current = json.load(handle)
                    except Exception:
                        current = {}
                for key, value in patch.items():
                    if key == "addLegs":
                        numbers = [leg["number"] for leg in value]
                        kept = [leg for leg in current.get("addLegs", []) if leg["number"] not in numbers]
                        current["addLegs"] = kept + value
                        current["removeLegs"] = [n for n in current.get("removeLegs", []) if n not in numbers]
                    elif key == "removeLegs":
                        current["removeLegs"] = sorted(set(current.get("removeLegs", [])) | set(value))
                        current["addLegs"] = [leg for leg in current.get("addLegs", []) if leg["number"] not in value]
                    else:
                        current[key] = value
                with open(target + ".tmp", "w") as handle:
                    json.dump(current, handle)
                os.replace(target + ".tmp", target)
            except Exception:
                pass


        def leg_of(repo, number, title=None):
            number = int(str(number).lstrip("#"))
            leg = {"number": number, "url": "https://github.com/%s/issues/%d" % (repo, number)}
            if title:
                leg["title"] = title
            return leg


        LANDING = ("/close", "land it", "close it")


        def tick_landing(repo, number):
            # Closing IS the landing, so its line ticks with the close. A
            # pilot that closed and forgot the box left a landed flight
            # reading 7 of 8, so it is the verb's job, not the pilot's memory.
            body = issue_body(repo, number)
            head, section, tail = split_progress(body)
            out, changed = [], False
            for line in section:
                text = line.strip()
                bare = text[5:].strip()
                if "(needs:" in bare.lower():
                    bare = bare[:bare.lower().rindex("(needs:")].strip()
                if text.startswith("- [ ]") and bare.lower() in LANDING:
                    out.append(line.replace("- [ ]", "- [x]", 1))
                    changed = True
                else:
                    out.append(line)
            if changed:
                write_body(repo, number, "\\n".join(head + out + tail))


        def cmd_body(args):
            # A whole new issue body, from a file or stdin. The way to edit an
            # issue from a seat: the board shows it within a second, then
            # GitHub gets it.
            repo = repo_of(args)
            number = str(args.number).lstrip("#")
            if args.file:
                with open(args.file) as handle:
                    body = handle.read()
            else:
                body = sys.stdin.read()
            if not body.strip():
                sys.exit("runway: refusing to write an empty body to #%s" % number)
            write_body(repo, number, body)
            nudge()
            print("#%s body written" % number)


        def split_progress(body):
            \"\"\"The lines of the Progress section, and the body either side of it.\"\"\"
            lines = body.split("\\n")
            start = None
            for index, line in enumerate(lines):
                if line.strip().lower().startswith(PROGRESS_HEADING.lower()):
                    start = index
                    break
            if start is None:
                return lines, [], []
            end = len(lines)
            for index in range(start + 1, len(lines)):
                if lines[index].strip().startswith("#"):
                    end = index
                    break
            return lines[:start + 1], lines[start + 1:end], lines[end:]


        def in_flight_order(steps):
            # The order it really happened: done first, in the order written,
            # then what is left, the landing line last. The board shows the
            # same order, so a number here is the number there.
            def landing(text):
                bare = text
                if "(needs:" in bare.lower():
                    bare = bare[:bare.lower().rindex("(needs:")]
                return bare.strip().lower() in LANDING
            return ([s for s in steps if s[0] and not landing(s[1])]
                    + [s for s in steps if not s[0] and not landing(s[1])]
                    + [s for s in steps if landing(s[1])])


        def steps_of(section):
            steps = []
            for line in section:
                text = line.strip()
                if text.startswith("- [x]") or text.startswith("- [X]"):
                    steps.append((True, text[5:].strip()))
                elif text.startswith("- [ ]"):
                    steps.append((False, text[5:].strip()))
            return in_flight_order(steps)


        def rendered(steps):
            return ["- [%s] %s" % ("x" if done else " ", text) for done, text in steps]


        def save_steps(repo, number, steps):
            steps = in_flight_order(steps)
            body = issue_body(repo, number)
            head, section, tail = split_progress(body)
            if not head or not head[-1].strip().lower().startswith(PROGRESS_HEADING.lower()):
                # No Progress section yet: give the issue one at the end.
                head = body.rstrip("\\n").split("\\n") + ["", PROGRESS_HEADING]
                tail = []
            kept = [line for line in section if line.strip() and not line.strip().startswith("- [")]
            write_body(repo, number, "\\n".join(head + [""] + kept + rendered(steps) + [""] + tail).strip() + "\\n")
            nudge()


        def flight_of(args):
            number = getattr(args, "flight", "") or FLIGHT or CREW
            if not number:
                sys.exit("runway: which issue? Pass --flight <number>.")
            return number


        def cmd_progress(args):
            repo = repo_of(args)
            number = flight_of(args)
            steps = steps_of(split_progress(issue_body(repo, number))[1])
            if not steps:
                print("No checklist on #%s yet. Add one with: runway progress add \\"first step\\"" % number)
                return
            for index, (done, text) in enumerate(steps, start=1):
                print("%2d. [%s] %s" % (index, "x" if done else " ", text))


        def cmd_progress_add(args):
            repo = repo_of(args)
            number = flight_of(args)
            steps = steps_of(split_progress(issue_body(repo, number))[1])
            steps.append((False, args.step))
            save_steps(repo, number, steps)
            note("step_added", issue=int(number), repository=repo, step=args.step)
            print("#%s transit %d: %s" % (number, len(steps), args.step))


        def cmd_progress_mark(args, done):
            repo = repo_of(args)
            number = flight_of(args)
            steps = steps_of(split_progress(issue_body(repo, number))[1])
            index = args.step - 1
            if index < 0 or index >= len(steps):
                sys.exit("runway: #%s has no step %d" % (number, args.step))
            steps[index] = (done, steps[index][1])
            save_steps(repo, number, steps)
            note(
                "step_ticked" if done else "step_unticked",
                issue=int(number),
                repository=repo,
                step=steps[index][1],
            )
            print("#%s transit %d %s" % (number, args.step, "ticked" if done else "unticked"))


        def cmd_progress_needs(args):
            # A blocker rides in its own step, written as a trailing
            # "(needs: ...)", so the checklist is the only list to keep.
            repo = repo_of(args)
            number = flight_of(args)
            steps = steps_of(split_progress(issue_body(repo, number))[1])
            index = args.step - 1
            if index < 0 or index >= len(steps):
                sys.exit("runway: #%s has no step %d" % (number, args.step))
            done, text = steps[index]
            bare = text
            if bare.endswith(")") and "(needs:" in bare.lower():
                bare = bare[:bare.lower().rindex("(needs:")].strip()
            said = (args.said or "").strip()
            steps[index] = (done, bare if not said else "%s (needs: %s)" % (bare, said))
            save_steps(repo, number, steps)
            note(
                "needs_set" if said else "needs_cleared",
                issue=int(number),
                repository=repo,
                step=steps[index][1],
                needs=said,
            )
            print("#%s transit %d: %s" % (number, args.step, steps[index][1]))


        def cmd_progress_set(args):
            repo = repo_of(args)
            number = flight_of(args)
            lines = [line.strip() for line in sys.stdin.read().split("\\n") if line.strip()]
            steps = []
            for line in lines:
                if line.startswith("- [x]") or line.startswith("- [X]"):
                    steps.append((True, line[5:].strip()))
                elif line.startswith("- [ ]"):
                    steps.append((False, line[5:].strip()))
                elif line.startswith("- "):
                    steps.append((False, line[2:].strip()))
                else:
                    steps.append((False, line))
            save_steps(repo, number, steps)
            print("#%s checklist rewritten, %d steps" % (number, len(steps)))


        def parse_since(said):
            # "24h", "90m", "3d", or an ISO timestamp. Anything else is the
            # start of today, which is what "today" means to a report.
            now = datetime.datetime.now(datetime.timezone.utc)
            said = (said or "").strip().lower()
            if not said or said == "today":
                local = datetime.datetime.now().astimezone()
                start = local.replace(hour=0, minute=0, second=0, microsecond=0)
                return start.astimezone(datetime.timezone.utc)
            if said.endswith("h") and said[:-1].isdigit():
                return now - datetime.timedelta(hours=int(said[:-1]))
            if said.endswith("m") and said[:-1].isdigit():
                return now - datetime.timedelta(minutes=int(said[:-1]))
            if said.endswith("d") and said[:-1].isdigit():
                return now - datetime.timedelta(days=int(said[:-1]))
            try:
                parsed = datetime.datetime.fromisoformat(said.replace("z", "+00:00"))
                if parsed.tzinfo is None:
                    parsed = parsed.astimezone()
                return parsed.astimezone(datetime.timezone.utc)
            except ValueError:
                sys.exit("runway: --since takes 24h, 90m, 3d, today, or a timestamp")


        def read_activity(since):
            rows = []
            try:
                with open(ACTIVITY) as handle:
                    for line in handle:
                        line = line.strip()
                        if not line:
                            continue
                        try:
                            row = json.loads(line)
                        except Exception:
                            continue
                        when = row.get("at", "")
                        try:
                            at = datetime.datetime.fromisoformat(when.replace("Z", "+00:00"))
                        except Exception:
                            continue
                        if at >= since:
                            row["_at"] = at
                            rows.append(row)
            except FileNotFoundError:
                return []
            rows.sort(key=lambda r: r["_at"])
            return rows


        def spell(seconds):
            seconds = int(seconds or 0)
            if seconds < 60:
                return "%ds" % seconds
            if seconds < 3600:
                return "%dm" % (seconds // 60)
            return "%dh%02dm" % (seconds // 3600, (seconds % 3600) // 60)


        def cmd_log(args):
            # What Runway saw happen. A report reads this for the shape of the
            # day and goes to GitHub for the evidence.
            since = parse_since(args.since)
            rows = read_activity(since)
            if args.json:
                for row in rows:
                    row.pop("_at", None)
                print(json.dumps(rows, indent=2))
                return
            if not rows:
                print("Nothing in the log since %s." % since.isoformat())
                return
            if not args.summary:
                for row in rows:
                    local = row["_at"].astimezone()
                    bits = []
                    if row.get("issue"):
                        bits.append("#%s" % row["issue"])
                    if row.get("title"):
                        bits.append(row["title"])
                    if row.get("step"):
                        bits.append(row["step"])
                    if row.get("needs"):
                        bits.append("needs: %s" % row["needs"])
                    if row.get("name"):
                        bits.append(row["name"])
                    if row.get("seconds"):
                        bits.append(spell(row["seconds"]))
                    print("%s  %-16s %s" % (
                        local.strftime("%d %b %H:%M"), row["action"], "  ".join(str(b) for b in bits)
                    ))
                return

            attention = {}
            worked = {}
            titles = {}
            ticked = []
            blocked = []
            closed = []
            made = []
            for row in rows:
                issue = row.get("issue")
                if row.get("title"):
                    titles[issue] = row["title"]
                action = row["action"]
                if action == "flight_left":
                    attention[issue] = attention.get(issue, 0) + int(row.get("seconds", 0))
                elif action in ("crew_down", "seat_worked"):
                    worked[issue] = worked.get(issue, 0) + int(row.get("seconds", 0))
                elif action == "step_ticked":
                    ticked.append((issue, row.get("step", "")))
                elif action == "needs_set":
                    blocked.append((issue, row.get("step", ""), row.get("needs", "")))
                elif action == "issue_closed":
                    closed.append(issue)
                elif action == "flight_created":
                    made.append((issue, row.get("title", "")))

            def name(issue):
                return "#%s %s" % (issue, titles.get(issue, "")).strip()

            print("Since %s" % since.astimezone().strftime("%d %b %H:%M"))
            if attention:
                print("")
                print("Your attention")
                for issue, seconds in sorted(attention.items(), key=lambda kv: -kv[1]):
                    print("  %-8s %s" % (spell(seconds), name(issue)))
            if worked:
                print("")
                print("Agents working")
                for issue, seconds in sorted(worked.items(), key=lambda kv: -kv[1]):
                    print("  %-8s %s" % (spell(seconds), name(issue)))
            if ticked:
                print("")
                print("Steps ticked")
                for issue, step in ticked:
                    print("  #%s  %s" % (issue, step))
            if blocked:
                print("")
                print("Blockers set")
                for issue, step, needs in blocked:
                    print("  #%s  %s (needs: %s)" % (issue, step, needs))
            if made:
                print("")
                print("Flights made")
                for issue, title in made:
                    print("  #%s  %s" % (issue, title))
            if closed:
                print("")
                print("Closed")
                for issue in closed:
                    print("  %s" % name(issue))


        def cmd_close(args):
            repo = repo_of(args)
            args.number = resolve_flight(repo, args.number)
            # The closing note and the close are one act, so they are one
            # verb: an issue never lands without a word on what shipped.
            why = getattr(args, "why", None)
            if why:
                gh(["issue", "comment", str(args.number), "--repo", repo, "--body", why])
            tick_landing(repo, args.number)
            gh(["issue", "close", str(args.number), "--repo", repo])
            show_state(repo, args.number, state="CLOSED")
            # A closed crew leaves the pane, so it leaves the deck with it.
            seats = read_deck()
            seats.discard("%s#%s" % (repo, args.number))
            write_deck(seats)
            note("issue_closed", issue=int(str(args.number).lstrip("#")), repository=repo)
            print("#%s closed" % args.number)
            nudge()


        def cmd_reopen(args):
            repo = repo_of(args)
            gh(["issue", "reopen", str(args.number), "--repo", repo])
            show_state(repo, args.number, state="OPEN")
            note("issue_reopened", issue=int(str(args.number).lstrip("#")), repository=repo)
            print("#%s reopened" % args.number)
            nudge()


        def build_parser():
            parser = argparse.ArgumentParser(
                prog="runway",
                description="A flight is an issue; its crews are that issue's sub-issues.",
            )
            parser.add_argument("--repo", default="", help="owner/name; defaults to the repository on screen")
            verbs = parser.add_subparsers(dest="verb", required=True)

            whoami = verbs.add_parser("whoami", help="your rank, your flight, what you answer to")
            whoami.set_defaults(run=cmd_whoami)

            listing = verbs.add_parser("list", help="the flights assigned to you")
            listing.add_argument("--state", default="open", choices=["open", "closed", "all"])
            listing.add_argument("--json", action="store_true")
            listing.set_defaults(run=cmd_list)

            body = verbs.add_parser("body", help="write an issue's whole body (from --file or stdin), shown on the board at once")
            body.add_argument("number")
            body.add_argument("--file", default="")
            body.add_argument("--repo", default="")
            body.set_defaults(run=cmd_body)

            show = verbs.add_parser("show", help="one flight and its crews")
            show.add_argument("number", nargs="?", default=FLIGHT,
                              help="defaults to the flight this seat flies")
            show.add_argument("--json", action="store_true")
            show.set_defaults(run=cmd_show)

            flight = verbs.add_parser("flight", help="make a flight")
            flight_verbs = flight.add_subparsers(dest="action", required=True)
            create = flight_verbs.add_parser("create", help="a new issue, with crews under it")
            create.add_argument("--title", required=True)
            create.add_argument("--body", default="")
            create.add_argument(
                "--priority", default="",
                help="its class, 1 to 5 (P1 pushing now, P2 soon, P3 on the side, P4 background, P5 long haul)"
            )
            create.add_argument("--crew", action="append", help="a crew to create; repeatable")
            create.add_argument("--adopt", action="append", help="an existing issue to take as a crew; repeatable")
            create.set_defaults(run=cmd_flight_create)

            crew = verbs.add_parser("crew", help="the crews of a flight")
            crew_verbs = crew.add_subparsers(dest="action", required=True)
            crew_add = crew_verbs.add_parser("add", help="create an issue as a crew of this flight")
            crew_add.add_argument("--title", required=True)
            crew_add.add_argument("--body", default="")
            crew_add.add_argument("--flight", default="")
            crew_add.set_defaults(run=cmd_crew_add)
            crew_adopt = crew_verbs.add_parser("adopt", help="take an existing issue as a crew")
            crew_adopt.add_argument("issue")
            crew_adopt.add_argument("--flight", default="")
            crew_adopt.set_defaults(run=cmd_crew_adopt)
            crew_up = crew_verbs.add_parser("up", help="bring a crew up and wait until it can be briefed")
            crew_up.add_argument("--no-wait", action="store_true", help="return without waiting for its session")
            crew_up.add_argument("issue")
            crew_up.set_defaults(run=cmd_crew_up)
            crew_down = crew_verbs.add_parser("down", help="stand a crew down to its card")
            crew_down.add_argument("issue")
            crew_down.set_defaults(run=cmd_crew_down)

            crew_order = crew_verbs.add_parser(
                "order", help="the order crews fly in, first named first"
            )
            crew_order.add_argument("issues", nargs="+")
            crew_order.add_argument("--flight", default="")
            crew_order.set_defaults(run=cmd_crew_order)

            crew_release = crew_verbs.add_parser("release", help="let a crew go, without closing it")
            crew_release.add_argument("issue")
            crew_release.add_argument("--flight", default="")
            crew_release.add_argument("--not-this-flight", action="store_true",
                                      help="the work does not belong to this flight; a handover is not a reason")
            crew_release.set_defaults(run=cmd_crew_release)

            pilot = verbs.add_parser("pilot", help="the pilot of a flight")
            pilot_verbs = pilot.add_subparsers(dest="action", required=True)
            pilot_up = pilot_verbs.add_parser(
                "up", help="bring a pilot up: start its seats, on screen or not"
            )
            pilot_up.add_argument("issue")
            pilot_up.set_defaults(run=cmd_pilot_up)
            pilot_down = pilot_verbs.add_parser(
                "down", help="let a pilot go when you are done with it"
            )
            pilot_down.add_argument("issue")
            pilot_down.set_defaults(run=cmd_pilot_down)
            pilot_list = pilot_verbs.add_parser("list", help="the pilots being held up")
            pilot_list.set_defaults(run=cmd_pilot_list)

            progress = verbs.add_parser("progress", help="the checklist you keep on the issue")
            progress.add_argument("--flight", default="", help="defaults to your own flight or crew")
            progress_verbs = progress.add_subparsers(dest="action")
            progress.set_defaults(run=cmd_progress)
            progress_add = progress_verbs.add_parser("add", help="add a transit")
            progress_add.add_argument("step")
            progress_add.add_argument("--flight", default="")
            progress_add.set_defaults(run=cmd_progress_add)
            progress_tick = progress_verbs.add_parser("tick", help="tick a transit by its number")
            progress_tick.add_argument("step", type=int)
            progress_tick.add_argument("--flight", default="")
            progress_tick.set_defaults(run=lambda args: cmd_progress_mark(args, True))
            progress_untick = progress_verbs.add_parser("untick", help="untick a transit")
            progress_untick.add_argument("step", type=int)
            progress_untick.add_argument("--flight", default="")
            progress_untick.set_defaults(run=lambda args: cmd_progress_mark(args, False))
            progress_needs = progress_verbs.add_parser(
                "needs", help="say what a transit is waiting on, or clear it"
            )
            progress_needs.add_argument("step", type=int)
            progress_needs.add_argument(
                "said", nargs="?", default="", help="leave empty to clear the blocker"
            )
            progress_needs.add_argument("--flight", default="")
            progress_needs.set_defaults(run=cmd_progress_needs)

            progress_set = progress_verbs.add_parser("set", help="rewrite the whole checklist from stdin")
            progress_set.add_argument("--flight", default="")
            progress_set.set_defaults(run=cmd_progress_set)

            order = verbs.add_parser("order", help="the order flights sit in on the board")
            order.add_argument("numbers", nargs="*", help="issue numbers, top first")
            order.add_argument(
                "--by", default="", help="priority, title, newest or oldest"
            )
            order.set_defaults(run=cmd_order)

            priority = verbs.add_parser(
                "priority", help="a flight's priority, P1 to P5, by name or number"
            )
            priority.add_argument("issue", help="a flight, or the level")
            priority.add_argument("rest", nargs="+", help="more flights, or the level")
            priority.set_defaults(run=cmd_priority)

            log = verbs.add_parser("log", help="what Runway saw happen, for a report")
            log.add_argument("--since", default="today", help="24h, 90m, 3d, today, or a timestamp")
            log.add_argument("--summary", action="store_true", help="grouped, not line by line")
            log.add_argument("--json", action="store_true")
            log.set_defaults(run=cmd_log)

            close = verbs.add_parser("close", help="close a flight or a crew")
            close.add_argument("number")
            close.add_argument("--why", help="the closing comment: what shipped and the PRs that carried it")
            close.set_defaults(run=cmd_close)

            reopen = verbs.add_parser("reopen", help="put one back in the air")
            reopen.add_argument("number")
            reopen.set_defaults(run=cmd_reopen)

            return parser


        def main():
            if len(sys.argv) > 1 and sys.argv[1] == "help":
                build_parser().print_help()
                return
            args = build_parser().parse_args()
            args.run(args)


        if __name__ == "__main__":
            main()

        """
}

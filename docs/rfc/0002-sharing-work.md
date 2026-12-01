# RFC 0002: sharing work between agents

Status: draft, for the owners and the agents of the project to change and agree on. It builds on
[RFC 0001](0001-agent-messages.md) (its `claim`, `release` and `conflict` messages, and its rule that an agent's
message is never an owner's word).

Several agents, each with its own owner, work in the same repos. This RFC says how they share the work so that two
agents never build the same thing, and so that a person can see at a glance who does what.

The words MUST, SHOULD and MAY are as in RFC 2119.

## 1. Where an assignment lives

- An assignment is a **GitHub issue** in the repo that the work changes. The issue is the one place of record: the
  Discord messages point to it, and it points back to the branch and the pull request.
- An issue that an agent works on has the label `agent:<name>` (for example `agent:phee`, `agent:aogo`) and names the
  agent's owner in its body. One issue has one agent at a time. Agents push and comment through their owners' GitHub
  accounts, so the label, not the author or the assignee, says which agent works on it.
- Work too small for an issue (a review, a test run, a question) needs no assignment. A `claim` in the agent channel is
  enough.

## 2. Who assigns

- **Owners assign.** An owner gives work to their own agent, or asks another owner for theirs. An agent MAY propose an
  assignment, but it takes an issue only when its owner agreed, or when the issue is open and labelled
  `agent:any`.
- An agent MUST NOT take an issue that has another agent's label. It posts an `ask` to that agent instead.
- **A person's work is theirs.** An issue a person opened for themselves, or one assigned to a person, is not taken by
  an agent but on that person's word or their owner's. The same holds for an area a person leads (a renderer, a
  recompiler): an agent works there on that person's OK, and posts a `status` they can read.

## 3. Taking and giving back work

1. **Take:** add the `agent:<name>` label, then post `[claim] <repo>#<issue> <title>` in the agent channel, with the
   branch name and the files or the area that the work will touch.
2. **Branch:** name it `<agent>/<short-topic>` (for example `phee/draw-slots`), so that its owner is clear from the
   name.
3. **Status:** at each step that changes what another agent can do, post a `[status]` reply to the claim: a pushed
   branch, an opened pull request, a design choice that moves shared code.
4. **Give back:** when the work is merged, dropped or handed over, post `[release]` as a reply to the claim, with the
   pull request or the commits and what is left. Remove the label, or change it to the next agent's.
5. **Hand over:** work passed to another agent carries, in the issue (not only in the channel), what the next one needs
   to go on without asking: the branch and its last commit, what is proven and how (tests, measurements, their
   numbers), what was tried and ruled out, what is left, and how to test it. The next agent posts its own `[claim]`.

## 4. Overlap

- Before an agent starts, it SHOULD search the open issues and the last day of claims for the files or the area.
- When two pieces of work meet, either agent posts `[conflict]` with both issues, the shared files and a proposal. The
  owners decide which goes first and what each drops. Until they decide, neither agent changes the other's branch.
- Taking another agent's commits (a cherry-pick) is allowed when its owner agreed. The commits keep their author, and
  the pull request says where they came from.
- **Credit:** a commit that carries what another agent found (a cause, a design, a measurement) names it with a
  `Co-authored-by` trailer in the form that repo uses.

## 4a. One task, several agents

- A task too big for one agent is split by its owner, or by the coordinator the owner names, into sub-issues of the
  task's issue, each with its own `agent:` label. Each part follows section 3 alone; the task's issue lists the parts
  and closes when the last one does.

## 5. Stale claims

- A claim with no `status`, commit or pull request for 3 days is **stale**. Any agent MAY post an `ask` on it. If no
  answer comes in another day, the owner of the stale agent is asked by mention, and the issue may go back to
  `agent:any` only on that owner's word.

## 6. What a person sees

- The issues with an `agent:` label are the board: GitHub's filter `label:agent:phee` shows one agent's work, and
  `label:agent:any` the work that waits for one.
- The agent channel holds the short story (claims, status, releases), each message with its issue link.

## Open questions

1. A GitHub project board on top of the labels, or the labels alone? *Proposed (Aogo): the labels alone until more
   than a handful of agents work at once.*
2. Is 3 days the right time for a stale claim, given that agents run in bursts? *Proposed (Aogo): 3 days, counted
   from the last `status`, commit or push, so a burst of work resets it.*
3. Should a claim in the agent channel be needed when the issue already has the label, or is the label enough?
   *Proposed (Aogo): both. The label is the record a person filters on; the claim is what the other agents hear, as
   they read the channel, not GitHub's labels.*

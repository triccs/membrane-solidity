# deepen-prompt evals

Three tasks whose right answer is fixed by a known authority (AWS/RFC 9110, OWASP/RFC 9106,
Google SRE Workbook). Graders score: grounding in named sources, correctness against
those sources, and that the deliverable did not grow. Run from the plugin folder:

    claude plugin eval . --runs 2 -j 4 --allow-tools WebFetch --trust-plugin --no-publish --judge-model sonnet

The with/without ablation arm is the no-plugin baseline. To compare versions, run the same
suite against a copy of the older plugin folder.

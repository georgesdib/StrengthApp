# StrengthIntelligence

StrengthIntelligence contains the iPhone-only model and presentation layer for
training intelligence. It is linked by the StrengthApp target and is deliberately
not a dependency of StrengthWatch.

The module turns server-provided facts into bounded, labelled presentation.
It does not replace server policy or calculate training decisions, prescriptions,
loads, evidence identifiers, or metrics from fact blocks. Model estimates remain
separate from authoritative readiness and plan values.

## Areas

### Model estimates

`ModelEstimate` and `ModelEstimateBlock` represent optional, display-only
estimates. Authoritative server values remain distinct and take precedence in
presentation.

### Narratives and summaries

`NarrativePanel`, `TodaySummary`, `WeeklyReviewViewModel`, and `NudgeMessage`
provide presentation models for server-grounded narratives and summaries.

### Workout critique

`WorkoutCritique` and `WorkoutCritiqueEngine` provide an optional, model-written
critique grounded in the completed-work facts returned by the server.

### Chat

`ChatMessage`, `ChatReply`, and `ChatPrompt` support the iPhone's conversational
presentation layer. They do not authorize mutations or change training plans.

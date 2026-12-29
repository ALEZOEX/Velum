package app.velum

// Absence alone selects the global policy. A failed identity check must propagate.
internal fun AppScope.resolve(selection: SubscriptionScope?): AppScope.Policy =
    if (selection == null) read()
    else AppScope.Policy(selection.mode, selection.identities).also(::validate)

@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        # Private helpers such as New-SqlConnectionString build values and change nothing.
        'PSUseShouldProcessForStateChangingFunctions'
        'PSUseSingularNouns'
        # False positives: parameters used inside nested script blocks, and -WhatIf that is
        # honoured by the functions Install-DuckDbLinkedServer calls.
        'PSReviewUnusedParameter'
        'PSShouldProcess'
    )
}

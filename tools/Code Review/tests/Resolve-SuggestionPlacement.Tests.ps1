#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Unit tests for the ```suggestion``` re-anchoring logic in
# Invoke-CopilotPRReview.ps1 (Resolve-SuggestionPlacement and its helpers).
#
# Regression coverage for ADO 640948 / microsoft/BCApps#8893: a single-line
# style suggestion (insert `this.`) was anchored to a neighbouring comment line
# instead of the statement it edits, which corrupts the file when applied.

BeforeAll {
    $env:COPILOT_PR_REVIEW_NOEXEC = '1'
    $script:ScriptPath = Join-Path $PSScriptRoot '..' 'scripts' 'Invoke-CopilotPRReview.ps1'
    . $script:ScriptPath
}

AfterAll {
    Remove-Item Env:\COPILOT_PR_REVIEW_NOEXEC -ErrorAction SilentlyContinue
}

Describe 'Get-LooseLineSimilarity' {
    It 'returns 1.0 for identical strings' {
        Get-LooseLineSimilarity 'abc' 'abc' | Should -Be 1.0
    }

    It 'scores a pure insertion high (subsequence preserved)' {
        # Original is a subsequence of the edited line -> similarity near 1.
        $orig = 'ReleaseQtyBase:=Abs(x)-CalcQtyToPickOnLotBase(line,lot)'
        $edit = 'ReleaseQtyBase:=Abs(x)-this.CalcQtyToPickOnLotBase(line,lot)'
        (Get-LooseLineSimilarity $orig $edit) | Should -BeGreaterThan 0.85
    }

    It 'scores unrelated lines low' {
        $a = '//quantitybecomessurplusthatLateBindingManagementcanmove'
        $b = 'ReleaseQtyBase:=Abs(x)-this.CalcQtyToPickOnLotBase(line,lot)'
        (Get-LooseLineSimilarity $a $b) | Should -BeLessThan 0.5
    }

    It 'treats two empty strings as identical' {
        Get-LooseLineSimilarity '' '' | Should -Be 1.0
    }
}

Describe 'Resolve-SuggestionPlacement (single-line)' {
    # Reconstructs the relevant window of WhseActivityRegister.Codeunit.al from
    # PR #8893 (1-based line numbers shown alongside).
    BeforeAll {
        $script:File = @(
            'begin'                                                                                              # 1
            '    if ReservationEntry.TrackingExists() then'                                                      # 2
            '        exit;'                                                                                       # 3
            ''                                                                                                    # 4
            '    if not PairedReservationEntry.Get(ReservationEntry."Entry No.", not ReservationEntry.Positive) then'  # 5
            '        exit;'                                                                                       # 6
            ''                                                                                                    # 7
            '    // Release only the reservation on the paired lot that this order will not pick itself. The freed'   # 8
            '    // quantity becomes surplus that Late Binding Management can move the blocking reservations of'  # 9
            '    // other documents onto, while keeping this orders reservation on each lot it picks from.'       # 10
            '    ReleaseQtyBase := Abs(ReservationEntry."Quantity (Base)") - CalcQtyToPickOnLotBase(WhseActivLine, PairedReservationEntry."Lot No.");'  # 11
            '    if ReleaseQtyBase <= 0 then'                                                                     # 12
            '        exit;'                                                                                       # 13
        )
    }

    It 're-anchors a this.-insertion to the statement, not the model comment anchor' {
        $suggestion = @('    ReleaseQtyBase := Abs(ReservationEntry."Quantity (Base)") - this.CalcQtyToPickOnLotBase(WhseActivLine, PairedReservationEntry."Lot No.");')
        # Model anchored at line 9 (a comment) — the bug.
        $r = Resolve-SuggestionPlacement -FileLines $script:File -AnchorLine 9 -SuggestedLines $suggestion
        $r | Should -Not -BeNullOrEmpty
        $r.startLine | Should -Be 11
        $r.endLine | Should -Be 11
    }

    It 'still re-anchors correctly when the model anchor is already right' {
        $suggestion = @('    ReleaseQtyBase := Abs(ReservationEntry."Quantity (Base)") - this.CalcQtyToPickOnLotBase(WhseActivLine, PairedReservationEntry."Lot No.");')
        $r = Resolve-SuggestionPlacement -FileLines $script:File -AnchorLine 11 -SuggestedLines $suggestion
        $r.startLine | Should -Be 11
        $r.endLine | Should -Be 11
    }

    It 'accepts an exact loose match at the anchor' {
        $suggestion = @('    if ReleaseQtyBase <= 0 then')
        $r = Resolve-SuggestionPlacement -FileLines $script:File -AnchorLine 12 -SuggestedLines $suggestion
        $r.startLine | Should -Be 12
        $r.endLine | Should -Be 12
    }

    It 'resolves a variable rename edit to the matching statement' {
        $file = @(
            'procedure Foo()'
            'var'
            '    MyValue: Integer;'
            'begin'
            '    MyValue := ComputeSomething(a, b, c);'
            '    Message(MyValue);'
            'end;'
        )
        $suggestion = @('    MyValue := ComputeSomethingElse(a, b, c);')
        $r = Resolve-SuggestionPlacement -FileLines $file -AnchorLine 4 -SuggestedLines $suggestion
        $r.startLine | Should -Be 5
        $r.endLine | Should -Be 5
    }

    It 'returns null (suppress) when no candidate is similar enough' {
        $file = @(
            'begin'
            '    DoSomethingCompletelyDifferent();'
            '    AndAnotherUnrelatedThing();'
            'end;'
        )
        $suggestion = @('    ReleaseQtyBase := Abs(x) - this.CalcQtyToPickOnLotBase(y, z);')
        $r = Resolve-SuggestionPlacement -FileLines $file -AnchorLine 2 -SuggestedLines $suggestion
        $r | Should -BeNullOrEmpty
    }

    It 'returns null when the best match is ambiguous against an equally-good runner-up' {
        # Two near-identical edit targets -> cannot choose confidently.
        $file = @(
            'begin'
            '    Total := Total + Qty;'
            '    Foo();'
            '    Total := Total + Qty;'
            'end;'
        )
        $suggestion = @('    Total := Total + QtyBase;')
        $r = Resolve-SuggestionPlacement -FileLines $file -AnchorLine 3 -SuggestedLines $suggestion
        $r | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-SuggestionPlacement (multi-line, unchanged behaviour)' {
    It 'finds an additive span where original lines are preserved' {
        $file = @(
            'begin'
            '    A();'
            '    C();'
            'end;'
        )
        # Suggestion inserts B() between A() and C() (both originals preserved).
        $suggestion = @('    A();', '    B();', '    C();')
        $r = Resolve-SuggestionPlacement -FileLines $file -AnchorLine 2 -SuggestedLines $suggestion
        $r.startLine | Should -Be 2
        $r.endLine | Should -Be 3
    }

    It 'returns null when a multi-line suggestion has no additive span' {
        $file = @(
            'begin'
            '    A();'
            '    C();'
            'end;'
        )
        $suggestion = @('    X();', '    Y();')
        $r = Resolve-SuggestionPlacement -FileLines $file -AnchorLine 2 -SuggestedLines $suggestion
        $r | Should -BeNullOrEmpty
    }
}

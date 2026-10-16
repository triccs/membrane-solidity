// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import {Inline as BeforeInline} from "../contracts/before/Inline.sol";
import {Inline as AfterInline} from "../contracts/after/Inline.sol";
import {Multiline as BeforeMultiline} from "../contracts/before/Multiline.sol";
import {Multiline as AfterMultiline} from "../contracts/after/Multiline.sol";
contract FormatterControlFlowTest {
    function test_InputsAndMultilineFormattingPreserveBehavior() public {
        BeforeInline a = new BeforeInline();
        BeforeMultiline b = new BeforeMultiline();
        AfterMultiline c = new AfterMultiline();
        require(a.probe(false) == 9 && a.probe(true) == 7, "input inline");
        require(b.probe(false) == 9 && b.probe(true) == 7, "input multiline");
        require(c.probe(false) == 9 && c.probe(true) == 7, "formatted multiline");
    }
    function test_FormatterMustPreserveInlineBehavior() public {
        BeforeInline a = new BeforeInline();
        AfterInline b = new AfterInline();
        require(b.probe(true) == a.probe(true), "true branch changed");
        require(b.probe(false) == a.probe(false), "false branch changed");
    }
    function test_CharacterizeObservedInlineFalseBranch() public {
        AfterInline a = new AfterInline();
        require(a.probe(false) == 0 && a.probe(true) == 7, "observed pinned formatter result");
    }
}

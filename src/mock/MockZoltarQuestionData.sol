// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import { ZoltarQuestionData } from "zoltar/ZoltarQuestionData.sol";

/// @notice Mock of ZoltarQuestionData. As in Zoltar, a question's id is the hash of its data and labels, and the
///         same question can't be created twice. It applies Zoltar's categorical answer rule. A label-less
///         (scalar) question is a placeholder: every answer is well-formed, because the scalar format may still
///         change. It doesn't check the label order, the times or the scalar fields: the Lituus side still
///         submits placeholder labels.
/// @dev Zoltar has no interface for this contract, so the mock implements none. It takes Zoltar's own
///      QuestionData struct and keeps the functions Zoltar and Lituus call under their Zoltar names, so it can
///      stand behind the ZoltarQuestionData type. The question data is stored, as Zoltar stores it, so a fork
///      costs about the same gas here.
contract MockZoltarQuestionData {
    mapping(uint256 questionId => uint256) public questionCreatedTimestamp;
    mapping(uint256 questionId => ZoltarQuestionData.QuestionData) private questions;
    mapping(uint256 questionId => string[]) private outcomeLabels;

    error QuestionAlreadyExists();

    /// @dev Zoltar's formula.
    function getQuestionId(ZoltarQuestionData.QuestionData memory data, string[] calldata outcomeOptions)
        public
        pure
        returns (uint256)
    {
        return uint256(keccak256(abi.encode(data, outcomeOptions)));
    }

    function createQuestion(ZoltarQuestionData.QuestionData memory data, string[] calldata outcomeOptions)
        external
        returns (uint256 questionId)
    {
        questionId = getQuestionId(data, outcomeOptions);
        if (questionCreatedTimestamp[questionId] != 0) revert QuestionAlreadyExists();
        questions[questionId] = data;
        outcomeLabels[questionId] = outcomeOptions;
        questionCreatedTimestamp[questionId] = block.timestamp;
    }

    /// @dev Zoltar's categorical rule: 0 is Invalid, 1..n are the labels, anything above is malformed.
    ///      No labels = scalar placeholder: nothing is malformed.
    function isMalformedAnswerOption(uint256 questionId, uint256 answer) external view returns (bool) {
        uint256 labelCount = outcomeLabels[questionId].length;
        if (labelCount == 0) return false;
        return answer > labelCount;
    }
}

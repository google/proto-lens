-- Copyright 2016 Google Inc. All Rights Reserved.
--
-- Use of this source code is governed by a BSD-style
-- license that can be found in the LICENSE file or at
-- https://developers.google.com/open-source/licenses/bsd

{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}

module Main where

import qualified Data.ByteString
import qualified Data.ByteString.Builder as Builder
import Data.Char (ord)
import Data.List (isInfixOf)
import qualified Data.Text.Lazy
import qualified Data.ProtoLens.Any as Any
import Data.ProtoLens (
    defMessage, decodeMessage, encodeMessage, Message, showMessage,
    showMessageShort, pprintMessage, register, showMessageWithRegistry,
    unknownFields )
import qualified Data.ProtoLens.Encoding.Wire as Wire
import Data.Proxy (Proxy(..))
import Lens.Family2 ((&), (.~))
import Proto.TextFormat
import Proto.TextFormat_Fields
import Test.QuickCheck (choose, counterexample, forAll, withMaxSuccess)
import Test.Tasty (testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@=?))
import Text.PrettyPrint (renderStyle, style, lineLength)

import Data.ProtoLens.TestUtil

def1 :: Test1
def1 = defMessage

def2 :: Test2
def2 = defMessage

def3 :: AnyHolder
def3 = defMessage

defBooleans :: Booleans
defBooleans = defMessage

failed1 :: Maybe Test1
failed1 = Nothing

showMessageWithLineLength :: Message a => Int -> a -> String
showMessageWithLineLength n = renderStyle style {lineLength=n} . pprintMessage

main :: IO ()
main = testMain
    [ readFrom "spaces" (Just $ def1 & a .~ 5) "  a: \n5  "
    , readFrom "string concat" (Just $ def1 & b .~ "abcdef")
          "b: \"a\"\"bcd\" \n   \"ef\""
    , readFrom "unicode" (Just $ def1 & b .~ "** † **") "b: \"** † **\""
    , readFrom "bad char" failed1 "a: 5="
    , readFrom "same line" (Just $ def1 & d .~ [1, 2, 3])
          "d: 1 d: 2    d: 3   "
    , readFrom "int field" (Just $ def1 & a .~ 5) "4: 5"
    , readFrom "bad int field" failed1 "1: 5"
    , readFrom "braces" (Just $ def2 & c.a .~ 5) "c { a: 5 }"
    , readFrom "bracesColon" (Just $ def2 & c.a .~ 5) "c: {  a: 5\n}"
    , readFrom "angles" (Just $ def2 & c.a .~ 5) "c < a: 5 >"
    , readFrom "anglesMultiLine" (Just $ def2 & c.a .~ 5) "c \n<  a: 5\n>"
    , readFrom "booleans"
               (Just $ defBooleans & aBool .~
                 [True, True, True, True, False, False, False, False])
               (Data.Text.Lazy.unlines
                 [ "a_bool: 1"
                 , "a_bool: true"
                 , "a_bool: True"
                 , "a_bool: t"
                 , "a_bool: 0"
                 , "a_bool: false"
                 , "a_bool: False"
                 , "a_bool: f"
                 ])
    -- TODO: Note that this test currently fails either way since
    -- extensions aren't implemented yet.  Keeping it around to make
    -- sure the test case still fails when they are.
    , readFrom "empty extension" failed1 "[]: 5"
    , testCase "Render same line" $
        "d: 1 d: 2 d: 3" @=? showMessage (def1 & d .~ [1, 2, 3])
    , testCase "Render multiple lines" $
        "d: 1\nd: 2\nd: 3" @=?
            showMessageWithLineLength 3 (def1 & d .~ [1, 2, 3])
    , testCase "Field order" $
        "b: \"xyz\" d: 1 d: 2 a: 3" @=?
            showMessage (def1 & b .~ "xyz"
                              & d .~ [1,2]
                              & a .~ 3)
    , readFrom
         ("Parse string with numeric escape sequences"
             ++ " (including ones we do not emit)")
          -- '\o172' == '\x7a' == 'z'
         (Just $ def1 & b .~ "\o1\o12\o123\x2\o172z3z3")
         (Data.Text.Lazy.pack "b: \"\\001\\012\\123\\002\\172\\x7a3\\1723\"")
    , readFrom
         ("Parse string with non-numeric escape sequences"
             ++ " (including ones we do not emit)")
         (Just $ def1 & b .~ "\a\b\f\n\r\t\v\\\'\"")
         (Data.Text.Lazy.pack "b: \"\a\b\f\n\r\t\v\\\\\\\'\\\"\"")
    , readFrom
         "Parse string with legal non-escaped \' quote character"
         (Just $ def1 & b .~ "'")
         (Data.Text.Lazy.pack "b: \"'\"")
    , testCase "Render string with escape sequences" $
        escapeRendered @=? showMessageShort escapeMessage
    , readFrom "Parse rendered string with escape sequences"
               (Just escapeMessage) (Data.Text.Lazy.pack escapeRendered)
    , testCase "Render bytes" $
         invalidUTF8BytesRendered @=? showMessage invalidUTF8BytesMessage
    , readFrom "Parse single-quote-delimited string"
         (Just $ def1 & b .~ "ab\o2") "b: \'ab\2\'"
    , readFrom "Non-UTF8 bytes"
         (Just invalidUTF8BytesMessage)
         (Data.Text.Lazy.pack invalidUTF8BytesRendered)
    , readFromWithRegistry
         anyRegistry
         "Parse any"
         (Just anyExpProto)
         anyExpText
    , readFromWithRegistry
         anyRegistry
         "Parse any (explicit)"
         (Just anyExpProto)
         explicitAnyExpText
    , testCase "Render any" $
        Data.Text.Lazy.unpack anyExpText @=? (showMessageWithRegistry anyRegistry anyExpProto <> "\n")
    , testCase "Render any unknown" $
        Data.Text.Lazy.unpack explicitAnyExpText @=? (showMessageWithRegistry test1Registry anyExpProto <> "\n")
    , let kNums = [0..99]  -- The default line limit is 100 so we exceed it.
          kExpected = unwords $ map (("d: " ++) . show) kNums
      in testCase "Render single line for debugString" $
          kExpected @=? showMessageShort (def1 & d .~ kNums)
    , testRecursionLimits
    ]
  where
    escapeMessage  = def1 & b
        .~ ("a\r\n\t\"\'\\" <> "bc\o030" <> "1" <> "\o109" <> "¢" <> "\o1")
    escapeRendered =
        -- 'a' followed by all the non-numeric escapes we emit:
        "b: \"a\\r\\n\\t\\\"\\\'\\\\"
        ++ "bc\\0301"      -- The last digit is a separate character, not part
                           -- of the escape.
        ++ "\\010" ++ "9"  -- Note that the 9 is a separate character
        ++ "\\302\\242"    -- UTF-8 for the cent symbol, '¢'.
        ++ "\\001"         -- Works fine at EOL.
        ++ "\""
    invalidUTF8BytesMessage =
        def1 & e .~ Data.ByteString.pack (map (fromIntegral . ord) "abc"
            ++ [0xC0, 0xC0, 0x0])  -- Invalid UTF8.
    invalidUTF8BytesRendered = "e: \"abc\\300\\300\\000\""

    anyRegistry =
      register (Proxy :: Proxy Test1) <>
      register (Proxy :: Proxy Test2)
    test1Registry =
      register (Proxy :: Proxy Test1)

    anyExpProto =
        def3 & thing1 .~ Any.pack (def1 & a .~ 3
                                        & b .~ "test"
                                        & d .~ [1,2,4,9]
                                        & e .~ "\0\0\0")
             & sub . thing2 .~
                          Any.pack (def2 & c . a .~ 35
                                         & c . b .~ "hello world"
                                         & c . d .~ [1,3,5]
                                         & c . e .~ "\n\n\n")
    anyExpText =
      Data.Text.Lazy.unlines
        [ "thing1 {"
        , "  [type.googleapis.com/text_format.Test1] {"
        , "    b: \"test\" d: 1 d: 2 d: 4 d: 9 e: \"\\000\\000\\000\" a: 3"
        , "  }"
        , "}"
        , "sub {"
        , "  thing2 {"
        , "    [type.googleapis.com/text_format.Test2] {"
        , "      c { b: \"hello world\" d: 1 d: 3 d: 5 e: \"\\n\\n\\n\" a: 35 }"
        , "    }"
        , "  }"
        , "}"
        ]
    explicitAnyExpText =
      Data.Text.Lazy.unlines
        [ "thing1 {"
        , "  [type.googleapis.com/text_format.Test1] {"
        , "    b: \"test\" d: 1 d: 2 d: 4 d: 9 e: \"\\000\\000\\000\" a: 3"
        , "  }"
        , "}"
        , "sub {"
        , "  thing2 {"
        , "    type_url: \"type.googleapis.com/text_format.Test2\""
        , "    value: \"\\n\\031 #\\n\\013hello world\\022\\003\\001\\003\\005\\032\\003\\n\\n\\n\""
        , "  }"
        , "}"
        ]

testRecursionLimits :: TestTree
testRecursionLimits = testGroup "Recursion depth limits"
    [ testCase "Any nesting at depth 100 expands completely" $ do
        let out = showMessageWithRegistry recursiveRegistry (nestAnyToTest1 100)
        assertBool "expected innermost Test1 field a: 42"
            ("a: 42" `isInfixOf` out)

    , testCase "sibling Any fields do not share depth budget" $ do
        -- thing1 at root uses 100 hops (1 + 99); sub.thing2 uses 100 hops
        -- (1 for sub + 1 for thing2 + 98).  Both should expand completely.
        let msg =
                def3 & thing1 .~ Any.pack (nestAnyToTest1 99)
                     & sub . thing2 .~ Any.pack (nestAnyToTest1 98)
            out = showMessageWithRegistry recursiveRegistry msg
        assertBool "expected both branches to expand without fallback"
            (not ("type_url:" `isInfixOf` out))

    , testCase "Any nesting at depth 101 falls back to raw type_url and value" $ do
        let out = showMessageWithRegistry recursiveRegistry (nestAnyToTest1 101)
        assertBool "expected fallback type_url for 101st Any"
            ("type_url: \"type.googleapis.com/text_format.Test1\"" `isInfixOf` out)

    , testCase "regular submessages count toward Any depth limit" $ do
        -- 1 hop for sub + 1 for thing2 + 99 inside = 101 total hops.
        let msg = def3 & sub . thing2 .~ Any.pack (nestAnyToTest1 99)
            out = showMessageWithRegistry recursiveRegistry msg
        assertBool "expected sub.thing2 at total depth 101 to fall back"
            ("type_url: \"type.googleapis.com/text_format.Test1\"" `isInfixOf` out)

    , testCase "regular submessages still print past depth 100" $ do
        -- At depth 100, remaining budget is 0: the regular submessage `sub`
        -- still renders while `thing2` inside it does not expand.
        let msg = wrapAnyHolder 100 (def3 & sub . thing2 .~ Any.pack (def1 & a .~ 42))
            out = showMessageWithRegistry recursiveRegistry msg
        assertBool "expected regular submessage `sub` to render past depth 100"
            ("sub {" `isInfixOf` out)
        assertBool "expected Any inside `sub` past depth 100 to fall back"
            ("type_url: \"type.googleapis.com/text_format.Test1\"" `isInfixOf` out)

    , testCase "unknown field nesting boundaries inside enclosing Any" $
        mapM_ checkCombinedBudget
            [ (90, 11)   -- Capped by the 10-level unknown-field limit.
            , (95, 5)    -- Exact fit within remaining budget.
            , (95, 6)    -- Clamped by remaining budget (5).
            , (100, 1)   -- Zero remaining budget: immediate raw-byte fallback.
            ]

    , testProperty "unknown fields share remaining budget with enclosing Any" $
        withMaxSuccess 20 $
        forAll (choose (88, 100)) $ \anyDepth ->
        forAll (choose (1, 15)) $ \unknownDepth ->
            let (expectedSubstr, matched) = combinedBudgetResult anyDepth unknownDepth
            in counterexample
                ("anyDepth=" ++ show anyDepth
                 ++ ", unknownDepth=" ++ show unknownDepth
                 ++ ", expectedSubstr=" ++ show expectedSubstr)
                matched

    , testCase "deeply nested Any chain renders with bounded output" $ do
        let wire = encodeMessage (nestAnyToTest1 1000)
        msg <- case decodeMessage wire :: Either String AnyHolder of
            Right m -> return m
            Left err -> assertFailure ("decodeMessage failed: " ++ err)
        let out = showMessageWithRegistry recursiveRegistry msg
        assertBool "expected raw AnyHolder fallback past depth 100"
            ("type_url: \"type.googleapis.com/text_format.AnyHolder\"" `isInfixOf` out)
        assertBool ("output unexpectedly large: " ++ show (length out))
            (length out < 500000)
    ]
  where
    recursiveRegistry =
        register (Proxy :: Proxy AnyHolder) <>
        register (Proxy :: Proxy Test1)

    leafVarInt = toStrictByteString (tagged 1 (VarInt 7))

    -- Wrap @inner@ inside @n@ layers of @AnyHolder { thing1 = Any.pack ... }@.
    wrapAnyHolder :: Int -> AnyHolder -> AnyHolder
    wrapAnyHolder 0 !inner = inner
    wrapAnyHolder n !inner = wrapAnyHolder (n - 1) (def3 & thing1 .~ Any.pack inner)

    -- Build an @AnyHolder@ whose @thing1@ holds @n@ nested @Any@ expansions
    -- ending in @Test1 { a = 42 }@.  Requires @n >= 1@.
    nestAnyToTest1 :: Int -> AnyHolder
    nestAnyToTest1 n =
        wrapAnyHolder (n - 1) (def3 & thing1 .~ Any.pack (def1 & a .~ 42))

    nestUnknownPayload :: Int -> Data.ByteString.ByteString -> Data.ByteString.ByteString
    nestUnknownPayload 0 !bs = bs
    nestUnknownPayload n !bs =
        nestUnknownPayload (n - 1)
            (toStrictByteString (tagged 1 (Lengthy (Builder.byteString bs))))

    combinedBudgetResult :: Int -> Int -> (String, Bool)
    combinedBudgetResult anyDepth unknownDepth =
        (expectedSubstr, expectedSubstr `isInfixOf` out)
      where
        payload = nestUnknownPayload (unknownDepth - 1) leafVarInt
        withUnknown = def3 & unknownFields .~ [Wire.TaggedValue 200 (Wire.Lengthy payload)]
        out = unwords (words (showMessageWithRegistry recursiveRegistry
                                (wrapAnyHolder anyDepth withUnknown)))
        expectedExpanded = min unknownDepth (min 10 (100 - anyDepth))
        expectedSubstr
          | expectedExpanded == 0 = "200: \""
          | expectedExpanded == unknownDepth =
              "200 { " ++ concat (replicate (expectedExpanded - 1) "1 { ") ++ "1: 7"
          | otherwise =
              "200 { " ++ concat (replicate (expectedExpanded - 1) "1 { ") ++ "1: \""

    checkCombinedBudget :: (Int, Int) -> IO ()
    checkCombinedBudget (anyDepth, unknownDepth) =
        let (expectedSubstr, matched) = combinedBudgetResult anyDepth unknownDepth
        in assertBool
            ("anyDepth=" ++ show anyDepth
             ++ ", unknownDepth=" ++ show unknownDepth
             ++ ", expectedSubstr=" ++ show expectedSubstr)
            matched
